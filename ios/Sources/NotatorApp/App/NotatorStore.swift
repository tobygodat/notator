import CNotatorCore
import CoreGraphics
import Foundation
import Observation
import SwiftUI
import UIKit
import os

/// Which popover is currently open on the floating chrome (mutually exclusive -> impossible to stack).
public enum ActiveCanvasPopover: Equatable, Sendable {
    case none
    case toolSettings(ToolKind)
    case colorPalette(slotIndex: Int)
    case sizeSlider(slotIndex: Int)
    case pageSettings
    case overflowMenu
    case pageInfo(fromOverflow: Bool)

    public var isPageInfo: Bool {
        if case .pageInfo = self { return true }
        return false
    }
}

struct NotebookShortcut: Identifiable, Equatable {
    let id: String
    let title: String
    let template: UInt8
}

struct CanvasInputLoopIdentity: Hashable, Sendable {
    let mode: CanvasInputLoopMode
    let generation: Int
}

/// Owns `NotificationCenter` observer tokens so `NotatorStore` stays clean under Swift 6 concurrency.
private final class LifecycleObserverBox: @unchecked Sendable {
    private var tokens: [NSObjectProtocol] = []

    func add(_ token: NSObjectProtocol) {
        tokens.append(token)
    }

    deinit {
        for token in tokens {
            NotificationCenter.default.removeObserver(token)
        }
    }
}

/// Root `@MainActor @Observable` state store bridging `NotatorBridge`, `MetalInkRenderer`,
/// the Claude-inspired Library sidebar/grid, and the edge-to-edge Metal editor canvas.
@MainActor
@Observable
public final class NotatorStore {
    private static let logger = Logger(subsystem: "com.tobygodat.notator", category: "NotatorStore")
    private static let preferredFitModeDefaultsKey = "notator.preferredFitMode"
    private static let toolsKey = "notator.tools.v1"
    private static let dockKey = "notator.dockEdge"
    private static let notebookKey = "notator.lastNotebook"
    private static let recentIDsKey = "notator.recentNotebookIDs"
    private static let recentLimit = 6
    private static func positionKey(_ id: String) -> String { "notator.position.\(id)" }

    public let bridge: NotatorBridge
    public let coordinator: NotatorLibraryCoordinator
    private let defaults: UserDefaults
    private let preferencesSync: PreferencesSyncController?
    private var isApplyingRemotePreferences = false
    let renderer: MetalInkRenderer?

    // Weak reference to live canvas view for dirty-rect invalidation & zoom reset
    private(set) weak var canvasView: MetalInkCanvasUIView?
    private weak var writingStripView: WritingStripCanvasUIView?

    // MARK: - Library State

    let notebookZoom = NotebookZoom()
    public var folders: [FolderItem] = []
    public var tags: [TagItem] = []
    public var notebooks: [NotebookItem] = []
    private var recentLinks: [NotebookShortcut] = []

    var notebookShortcuts: ArraySlice<NotebookShortcut> {
        let activeID = activeNotebook?.id
        return recentLinks.filter { $0.id != activeID }.prefix(Self.recentLimit - 1)
    }

    public var allNotebooksCount: Int = 0
    public var pinnedNotebooksCount: Int = 0
    public var recentNotebooksCount: Int = 0

    public var activeFilter: LibraryFilter = .allNotes
    var sidebarSelection: LibraryFilter? { activeNotebook == nil ? activeFilter : nil }
    public var searchQuery: String = ""
    public var layoutMode: LibraryLayoutMode = .grid

    // MARK: - Active Editor State

    var agentShare: AgentShare?
    var showingAgentSheet = false
    public var activeNotebook: NotebookDetail? = nil {
        didSet {
            guard let agentShare else { return }
            if activeNotebook?.id != oldValue?.id {
                agentShare.stop()
            } else {
                agentShare.publish()
            }
        }
    }
    private(set) var scratchPaper: NotatorStore?
    @ObservationIgnored private weak var scratchOwner: NotatorStore?
    var isScratchPaper: Bool { scratchOwner != nil }
    public var activePageIndex: Int = 0 {
        didSet {
            if activePageIndex != oldValue {
                spaceInsertionPageID = nil
                agentShare?.publish()
            }
        }
    }

    private enum EraserHold { case idle, held, finishingStroke }
    private var eraserHold = EraserHold.idle
    var isUsingTemporaryEraser: Bool { eraserHold != .idle }
    private(set) var spaceInsertionPageID: String?

    // A held tool is a temporary input override. Keep preferences and Pencil
    // double-tap history independent of the finger resting on the dock.
    public var toolSettings: ToolSettings {
        get {
            guard isUsingTemporaryEraser else { return savedToolSettings }
            var settings = savedToolSettings
            settings.activeTool = .eraser
            settings.drawWithFinger = false
            settings.eraserAutoDeselect = false
            return settings
        }
        set {
            guard !isUsingTemporaryEraser else { return }
            savedToolSettings = newValue
        }
    }

    private var savedToolSettings = ToolSettings() {
        didSet {
            guard !isBenchmarkRunning, savedToolSettings != oldValue else { return }
            if savedToolSettings.activeTool != oldValue.activeTool {
                spaceInsertionPageID = nil
                previousTool = oldValue.activeTool
            }
            if let scratchOwner {
                if scratchOwner.toolSettings != toolSettings { scratchOwner.toolSettings = toolSettings }
                return
            }
            if let scratchPaper, scratchPaper.toolSettings != toolSettings {
                scratchPaper.toolSettings = toolSettings
            }
            guard !isApplyingRemotePreferences, settingsWrite == nil else { return }
            // Combine mutations from applying a preset and keep encoding outside input delivery.
            settingsWrite = Task { [weak self] in
                guard !Task.isCancelled else { return }
                self?.persistToolSettings()
            }
        }
    }
    @ObservationIgnored private var settingsWrite: Task<Void, Never>?
    private(set) var previousTool: ToolKind = .eraser
    @ObservationIgnored var penDockFrame: CGRect = .null
    private static let floatingKey = "notator.floatingDock"
    var floatingDock = CGPoint(x: 0.5, y: 0.5) {
        didSet { defaults.set([Double(floatingDock.x), Double(floatingDock.y)], forKey: Self.floatingKey) }
    }
    public var dockEdge: DockEdge = .bottom {
        didSet {
            defaults.set(dockEdge.rawValue, forKey: Self.dockKey)
            if !isApplyingRemotePreferences && !isScratchPaper {
                preferencesSync?.pushDockEdge(dockEdge)
            }
        }
    }

    public var canUndo: Bool = false
    public var canRedo: Bool = false
    public var preferredFitMode: PreferredFitMode = .fitPage
    public var currentRelativeZoom: CGFloat = 1.0
    public var isZoomInteracting: Bool = false
    public var canvasRevision: Int = 0
    public var thumbnailRevision: Int = 0

    private(set) var newNoteStyles = NewNoteStyles()

    // Lasso selection UI
    public var lassoSelectedCount: UInt32 = 0
    public var lassoSelectionScreenRect: CGRect? = nil
    public var lassoHasClipboard: Bool = false

    // Pull-to-add page gesture state
    public var pullToAddProgress: CGFloat = 0
    public var isPullToAddArmed: Bool = false

    // PDF import state
    public var isImportingPDF: Bool = false
    public var pdfImportError: String? = nil

    // Magnified handwriting strip state
    public var isWritingStripVisible: Bool = false
    public var writingStripAutoAdvance: Bool = true
    public var writingStripZoom: CGFloat = WritingStripState.defaultZoom
    @ObservationIgnored var isWritingStripStrokeActive: Bool = false
    @ObservationIgnored private var writingStripOriginByPageId: [String: CGPoint] = [:]

    // MARK: - Chrome Visibility & Popovers

    public var columnVisibility: NavigationSplitViewVisibility = .detailOnly
    public var activePopover: ActiveCanvasPopover = .none
    public var focusMode: Bool = false
    public var isChromeAutoFaded: Bool = false
    private var transientWhisper: String?
    public var whisperToastText: String? {
        get { transientWhisper ?? (spaceInsertionPageID == nil ? nil : "Tap between lines to insert space") }
        set { transientWhisper = newValue }
    }

    // Pencil Pro Squeeze radial/mini-palette
    public var isSqueezePaletteVisible: Bool = false
    public var squeezePaletteAnchor: CGPoint = .zero

    // Exported PDF share URL
    public var exportedPDFURL: URL? = nil

    // Built-in 120Hz Benchmark Harness & Opt-In Physical Pencil Latency state
    public var isBenchmarkRunning: Bool = false
    public var benchmarkProgressText: String? = nil
    public var latestBenchmarkReport: InkBenchmarkReport? = nil
    public var inputLoopMode: CanvasInputLoopMode
    private(set) var inputLoopCanvasGeneration: Int = 0
    public var isPencilLatencyRecording: Bool = false
    public var isPencilLatencyFinalizing: Bool = false
    public var latestPencilLatencyReport: PencilLatencyReport? = nil
    @ObservationIgnored public private(set) var lastPageSaveCompletedTime: CFTimeInterval = 0

    // Persistence error state (surfaced when a background autosave or flush barrier fails)
    public var lastSaveError: String? = nil
    public var backupError: String? = nil

    private struct PendingPencilLatencyStart {
        let requestedMode: CanvasInputLoopMode
        weak var outgoingCanvas: MetalInkCanvasUIView?
    }

    @ObservationIgnored private(set) var hasUnmirroredLocalScratchEdits: Bool = false
    private var whisperDismissTask: Task<Void, Never>?
    private var pendingSaveTask: Task<Void, Never>?
    private var hasPendingPageSave: Bool = false
    private var firstDirtySaveUptime: TimeInterval? = nil
    private let lifecycleObserverBox = LifecycleObserverBox()
    private var openedBridgePageId: String? = nil
    @ObservationIgnored private var hasUnpublishedThumbnailInvalidation: Bool = false
    private let benchmarkRunner = InkBenchmarkRunner()
    private var didTriggerLaunchBenchmark: Bool = false
    @ObservationIgnored private(set) var activePencilLatencyRecorder: PencilLatencyRecorder? = nil
    @ObservationIgnored private(set) weak var pencilLatencyRecorderCanvasView: MetalInkCanvasUIView? = nil
    @ObservationIgnored private var pendingPencilLatencyStart: PendingPencilLatencyStart? = nil
    @ObservationIgnored private weak var tornDownSwappedCanvas: MetalInkCanvasUIView? = nil
    @ObservationIgnored private var pencilLatencyFinalizeTask: Task<Void, Never>? = nil
    @ObservationIgnored private var activeCanvasHostToken: UUID? = nil
    private static let inputLoopModeDefaultsKey = "notator.diagnostics.inputLoopMode"

    var canvasInputLoopIdentity: CanvasInputLoopIdentity {
        CanvasInputLoopIdentity(mode: inputLoopMode, generation: inputLoopCanvasGeneration)
    }

    var hasPendingPencilLatencyStart: Bool {
        pendingPencilLatencyStart != nil
    }

    public var activePage: PageSummary? {
        guard let nb = activeNotebook, nb.pages.indices.contains(activePageIndex) else {
            return nil
        }
        return nb.pages[activePageIndex]
    }

    public init(
        bridge: NotatorBridge = NotatorBridge(),
        defaults: UserDefaults = .standard,
        coordinator: NotatorLibraryCoordinator? = nil,
        preferencesSync: PreferencesSyncController? = nil
    ) {
        self.defaults = defaults
        inputLoopMode = CanvasInputLoopMode.startupMode(
            override: CanvasInputLoopMode.launchOverride,
            saved: defaults.string(forKey: Self.inputLoopModeDefaultsKey),
            isPad: UIDevice.current.userInterfaceIdiom == .pad,
            supportsUIUpdateLink: CanvasInputLoopMode.isUIUpdateLinkSupportedByOS
        )
        self.bridge = bridge
        self.coordinator = coordinator ?? (
            bridge.usesDefaultDatabase ? .shared : NotatorLibraryCoordinator(pdfStore: nil)
        )
        self.preferencesSync = preferencesSync ?? (
            bridge.usesDefaultDatabase && CloudKitSyncCoordinator.systemSyncEnabled
                ? PreferencesSyncController() : nil
        )
        self.renderer = MetalInkRenderer()
        newNoteStyles = NewNoteStyles(defaults: defaults)
        if let data = defaults.data(forKey: Self.toolsKey),
           let settings = try? PropertyListDecoder().decode(ToolSettings.self, from: data) {
            toolSettings = settings
            previousTool = settings.activeTool == .eraser ? settings.previousDrawingTool : .eraser
        }
        if let point = defaults.array(forKey: Self.floatingKey) as? [Double], point.count == 2,
           point.allSatisfy({ (0...1).contains($0) }) {
            floatingDock = CGPoint(x: point[0], y: point[1])
        }
        if let value = defaults.string(forKey: Self.dockKey), let edge = DockEdge(rawValue: value) {
            dockEdge = edge
        }
        if let rawMode = defaults.string(forKey: Self.preferredFitModeDefaultsKey),
           let savedMode = PreferredFitMode(rawValue: rawMode) {
            self.preferredFitMode = savedMode
        }
        renderer?.pdfTextureCache.onTextureReady = { [weak self] in
            self?.canvasView?.requestRedraw()
            self?.writingStripView?.requestRedraw()
        }
        self.preferencesSync?.onRemoteUpdate = { [weak self] remoteTools, remoteDock in
            guard let self else { return }
            self.settingsWrite?.cancel()
            self.settingsWrite = nil
            self.isApplyingRemotePreferences = true
            defer { self.isApplyingRemotePreferences = false }
            if let remoteTools, self.savedToolSettings != remoteTools {
                self.savedToolSettings = remoteTools
                if let data = try? PropertyListEncoder().encode(remoteTools) {
                    self.defaults.set(data, forKey: Self.toolsKey)
                }
                self.syncBrush()
            }
            if let remoteDock, self.dockEdge != remoteDock {
                self.dockEdge = remoteDock
            }
        }
        self.preferencesSync?.pullRemotePreferences()
        registerLifecycleSaveObservers()
        self.coordinator.register(self)
        self.coordinator.pruneOrphanedPDFs(using: bridge)
        reloadLibrary()

        // Open the most recent notebook on cold launch, or create a clean first note
        let lastID = defaults.string(forKey: Self.notebookKey)
        if let first = notebooks.first(where: { $0.id == lastID }) ?? notebooks.first {
            openNotebook(id: first.id)
        } else if let blankId = createNotebook(title: "Untitled Note", surface: .warmAlabaster, template: .dotted) {
            // Suppress syncing untouched cold-launch blank notes so fresh installs don't pollute iCloud.
            _ = bridge.setNotebookAutoBlank(id: blankId, isAutoBlank: true)
        }
    }

    // The side sheet has independent ink, history and autosave. Share the Metal cache budget
    // but keep its database outside the document so normal export cannot include private notes.
    private init(scratchFor owner: NotatorStore, database: URL) {
        bridge = NotatorBridge(databaseURL: database)
        coordinator = owner.coordinator
        defaults = owner.defaults
        preferencesSync = nil
        renderer = owner.renderer
        scratchOwner = owner
        inputLoopMode = owner.inputLoopMode
        toolSettings = owner.toolSettings
        preferredFitMode = .fitWidth
        guard bridge.isReady else { return }
        registerLifecycleSaveObservers()
        if let notebook = bridge.listNotebooks().first {
            openNotebook(id: notebook.id)
        } else {
            createNotebook(title: "Scratch Paper", widthPt: 396, heightPt: 612)
        }
    }

    private func scratchDirectory(for notebookId: String) -> URL {
        let key = Data(notebookId.utf8).base64EncodedString().replacingOccurrences(of: "/", with: "_")
        return bridge.databaseURL.appendingPathExtension("scratch").appendingPathComponent(key, isDirectory: true)
    }

    func openScratchPaper() {
        guard let id = activeNotebook?.id, scratchPaper == nil, !isScratchPaper, !isBenchmarkRunning, !isUsingTemporaryEraser,
              !isMainCanvasStrokeActive, !isWritingStripStrokeActive else { return }
        let database = scratchDirectory(for: id).appendingPathComponent("paper.sqlite")
        let paper = NotatorStore(scratchFor: self, database: database)
        guard paper.activePage != nil, paper.commitActivePageOpenIfNeeded() else {
            showWhisper("Couldn’t open scratch paper. Try again.")
            return
        }
        setWritingStripVisible(false)
        scratchPaper = paper
    }

    /// Mirrors the currently open scratch paper's committed strokes into the main DB's
    /// `scratch_sheets` table so iCloud sync stays current on backgrounding, autosave, and close.
    /// Returns `false` if an open scratch paper failed to read or mirror into the main DB.
    @discardableResult
    func mirrorOpenScratchPaperToMainDB() -> Bool {
        guard !isScratchPaper, let paper = scratchPaper else { return true }
        guard paper.hasUnmirroredLocalScratchEdits else { return true }
        guard let nbId = activeNotebook?.id,
              let scratchPage = paper.activePage,
              let blob = paper.bridge.syncReadRecordBlob(recordType: "Page", recordId: scratchPage.id)
        else { return false }
        guard bridge.upsertScratchSheet(
            notebookId: nbId,
            widthPt: scratchPage.widthPoints,
            heightPt: scratchPage.heightPoints,
            strokesBlob: blob
        ) else {
            return false
        }
        paper.hasUnmirroredLocalScratchEdits = false
        coordinator.cloudSync.notifyLocalChanges()
        return true
    }

    private func closeScratchPaperWithoutMirroring() {
        guard let paper = scratchPaper else { return }
        paper.canvasView?.tearDownInputLoops()
        paper.bridge.close()
        scratchPaper = nil
    }

    /// Updates or closes an open scratch paper when a remote CloudKit `ScratchSheet` upsert or delete arrives.
    func handleRemoteScratchUpdate(notebookId: String, deleted: Bool) {
        guard !isScratchPaper, activeNotebook?.id == notebookId else { return }
        if deleted {
            closeScratchPaperWithoutMirroring()
            return
        }
        guard let paper = scratchPaper, !paper.isMainCanvasStrokeActive else { return }
        // Reopen cleanly from the freshly updated local scratch file without mirroring stale ink back.
        closeScratchPaperWithoutMirroring()
        openScratchPaper()
    }

    @discardableResult
    func closeScratchPaper() -> Bool {
        guard let paper = scratchPaper else { return true }
        guard !paper.isMainCanvasStrokeActive else { return false }
        paper.rememberCanvasPosition()
        paper.flushPendingPageSave(force: true)
        guard paper.lastSaveError == nil else {
            showWhisper("Scratch paper couldn’t save. Try closing it again.")
            return false
        }
        paper.canvasView?.tearDownInputLoops()
        mirrorOpenScratchPaperToMainDB()
        _ = paper.bridge.checkpointStorage()
        paper.bridge.close()
        scratchPaper = nil
        return true
    }

    func registerCanvasHost(_ token: UUID) {
        activeCanvasHostToken = token
    }

    func unregisterCanvasHost(_ token: UUID) {
        guard activeCanvasHostToken == token else { return }
        activeCanvasHostToken = nil
        if isBenchmarkRunning { cancelBenchmark() }
        cancelPencilLatencyRecording()
        if let currentCanvas = canvasView, currentCanvas.isSwappedOnInputModeChange, currentCanvas.window == nil {
            canvasView = nil
        }
    }

    func attachCanvasView(_ view: MetalInkCanvasUIView) {
        // Guard against stale swapped canvas callbacks whose mode no longer matches or whose loop was torn down.
        if view.isSwappedOnInputModeChange && view.inputLoopMode != inputLoopMode {
            return
        }
        if tornDownSwappedCanvas === view {
            return
        }
        if let pending = pendingPencilLatencyStart, pending.outgoingCanvas === view {
            return
        }

        if isBenchmarkRunning, canvasView !== view { cancelBenchmark() }
        self.canvasView = view
        tornDownSwappedCanvas = nil
        if !view.isSwappedOnInputModeChange {
            view.setInputLoopMode(inputLoopMode)
        }

        if let pending = pendingPencilLatencyStart {
            pendingPencilLatencyStart = nil
            guard pending.requestedMode == inputLoopMode,
                  view.inputLoopMode == pending.requestedMode,
                  activePage != nil,
                  !isBenchmarkRunning,
                  !isPencilLatencyRecording,
                  !isPencilLatencyFinalizing
            else { return }
            beginPencilLatencyRecording(on: view, requestedMode: pending.requestedMode)
            return
        }

        if isPencilLatencyRecording, let activePencilLatencyRecorder {
            guard view.inputLoopMode == activePencilLatencyRecorder.requestedInputMode else {
                cancelPencilLatencyRecording()
                return
            }
            if let boundCanvas = pencilLatencyRecorderCanvasView, boundCanvas !== view {
                boundCanvas.attachPencilLatencyRecorder(nil)
            }
            pencilLatencyRecorderCanvasView = view
            view.attachPencilLatencyRecorder(activePencilLatencyRecorder)
        }
    }

    func attachWritingStripView(_ view: WritingStripCanvasUIView) {
        self.writingStripView = view
    }

    func detachWritingStripView(_ view: WritingStripCanvasUIView) {
        if self.writingStripView === view {
            self.writingStripView = nil
        }
        isWritingStripStrokeActive = false
        canvasView?.updateWritingStripTargetRect(nil, pageId: nil)
    }

    var isMainCanvasStrokeActive: Bool {
        canvasView?.isPrimaryStrokeActive ?? false
    }

    private func persistToolSettings() {
        settingsWrite = nil
        guard !isBenchmarkRunning, let data = try? PropertyListEncoder().encode(savedToolSettings) else { return }
        defaults.set(data, forKey: Self.toolsKey)
        if !isApplyingRemotePreferences && !isScratchPaper {
            preferencesSync?.pushToolSettings(savedToolSettings)
        }
    }

    func position(for notebookID: String) -> NotebookPosition? {
        guard let data = defaults.data(forKey: Self.positionKey(notebookID)) else { return nil }
        return try? PropertyListDecoder().decode(NotebookPosition.self, from: data)
    }

    func rememberCanvasPosition() {
        guard !isBenchmarkRunning, let notebookID = activeNotebook?.id,
              let position = canvasView?.position(in: notebookID), position.pageID == activePage?.id,
              let data = try? PropertyListEncoder().encode(position) else { return }
        defaults.set(data, forKey: Self.positionKey(notebookID))
    }

    func saveWorkspacePreferences() {
        rememberCanvasPosition()
        if settingsWrite != nil {
            settingsWrite?.cancel()
            persistToolSettings()
        }
    }

    // MARK: - Library Operations

    public func reloadLibrary() {
        folders = bridge.listFolders()
        tags = bridge.listTags()

        let all = bridge.listNotebooks()
        if !isBenchmarkRunning && !isScratchPaper { refreshRecentLinks(from: all) }
        allNotebooksCount = all.count
        pinnedNotebooksCount = all.filter(\.isPinned).count
        let weekAgo = Int64(Date().addingTimeInterval(-7 * 86_400).timeIntervalSince1970)
        recentNotebooksCount = all.filter { $0.updatedAt >= weekAgo }.count

        let query = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        applyFilter(to: query.isEmpty ? all : bridge.listNotebooks(searchQuery: query), weekAgo: weekAgo)
    }

    // Build this small title-menu snapshot on library changes, never while laying out the canvas.
    private func refreshRecentLinks(from all: [NotebookItem]) {
        let ids = defaults.stringArray(forKey: Self.recentIDsKey) ?? []
        var items = ids.prefix(Self.recentLimit).compactMap { id in all.first { $0.id == id } }
        for item in all {
            guard items.count < Self.recentLimit else { break }
            if !items.contains(where: { $0.id == item.id }) { items.append(item) }
        }
        recentLinks = items.map { NotebookShortcut(id: $0.id, title: $0.title, template: $0.firstPageTemplateRaw) }
    }

    private func rememberNotebook(_ notebook: NotebookDetail) {
        recentLinks.removeAll { $0.id == notebook.id }
        let link = NotebookShortcut(id: notebook.id, title: notebook.title, template: notebook.firstPageTemplateRaw)
        recentLinks.insert(link, at: 0)
        if recentLinks.count > Self.recentLimit { recentLinks.removeLast() }
        defaults.set(recentLinks.map(\.id), forKey: Self.recentIDsKey)
    }

    func switchNotebook(to id: String) {
        guard !isBenchmarkRunning, !isImportingPDF, !isPencilLatencyRecording, !isPencilLatencyFinalizing,
              !isMainCanvasStrokeActive, !isWritingStripStrokeActive,
              scratchPaper?.isMainCanvasStrokeActive != true, !isUsingTemporaryEraser,
              notebookShortcuts.contains(where: { $0.id == id }) else { return }
        openNotebook(id: id)
    }

    public func applyCurrentFilter() {
        let weekAgo = Int64(Date().addingTimeInterval(-7 * 86_400).timeIntervalSince1970)
        applyFilter(to: bridge.listNotebooks(searchQuery: searchQuery), weekAgo: weekAgo)
    }

    private func applyFilter(to items: [NotebookItem], weekAgo: Int64) {
        switch activeFilter {
        case .allNotes: notebooks = items
        case .pinned: notebooks = items.filter(\.isPinned)
        case .recent: notebooks = items.filter { $0.updatedAt >= weekAgo }
        case .folder(let id): notebooks = items.filter { $0.folderId == id }
        case .tag(let id): notebooks = items.filter { $0.tags.contains { $0.id == id } }
        }
    }

    @discardableResult
    public func createNotebook(
        title: String = "Untitled Note",
        folderId: String? = nil,
        surface: NotatorTokens.PaperSurface = .warmAlabaster,
        template: NotatorTokens.PaperTemplate = .dotted,
        widthPt: Float = 612,
        heightPt: Float = 792
    ) -> String? {
        let targetFolder: String? = if let folderId {
            folderId
        } else if case .folder(let fid) = activeFilter {
            fid
        } else {
            nil
        }

        guard let newId = bridge.createNotebookWithSize(
            title: title,
            folderId: targetFolder,
            surface: surface,
            template: template,
            widthPt: widthPt,
            heightPt: heightPt
        ) else { return nil }

        reloadLibrary()
        openNotebook(id: newId)
        if !isScratchPaper {
            coordinator.notifyLibraryDidChange(from: self)
        }
        return newId
    }

    @discardableResult
    public func createNotebook(
        preset: NewNotePreset,
        title: String = "Untitled Note",
        folderId: String? = nil
    ) -> String? {
        guard let id = createNotebook(
            title: title,
            folderId: folderId,
            surface: preset.surface,
            template: preset.template,
            widthPt: preset.widthPoints,
            heightPt: preset.heightPoints
        ) else { return nil }
        newNoteStyles.record(preset, defaults: defaults)
        return id
    }

    public func openNotebook(id: String) {
        guard closeScratchPaper() else { return }
        spaceInsertionPageID = nil
        endTemporaryEraser()
        writingStripView?.cancelActiveStrokeIfNeeded()
        rememberCanvasPosition()
        flushPendingPageSave(force: true)
        guard let detail = bridge.getNotebookDetail(id: id) else { return }
        let lastPageID = position(for: id)?.pageID
        activeNotebook = detail
        activePageIndex = detail.pages.firstIndex { $0.id == lastPageID } ?? 0
        if !isBenchmarkRunning && !isScratchPaper {
            defaults.set(id, forKey: Self.notebookKey)
            rememberNotebook(detail)
        }
        setChromeAutoFaded(false)
        activePopover = .none
        isSqueezePaletteVisible = false
        lassoSelectedCount = 0
        lassoSelectionScreenRect = nil

        openedBridgePageId = nil
        if commitActivePageOpenIfNeeded() {
            canvasRevision &+= 1
        }
        if !isScratchPaper {
            for assetId in Set(detail.pages.compactMap(\.pdfAssetId)) {
                coordinator.cloudSync.ensurePDFAssetAvailable(assetId: assetId)
            }
        }
    }

    public func closeActiveNotebookToLibrary() {
        guard closeScratchPaper() else { return }
        spaceInsertionPageID = nil
        endTemporaryEraser()
        if isBenchmarkRunning { cancelBenchmark() }
        writingStripView?.cancelActiveStrokeIfNeeded()
        cancelPencilLatencyRecording()
        rememberCanvasPosition()
        flushPendingPageSave(force: true)
        activeNotebook = nil
        restoreWritingControls()
        openedBridgePageId = nil
        activePopover = .none
        isSqueezePaletteVisible = false
        isWritingStripVisible = false
        canvasView?.updateWritingStripTargetRect(nil, pageId: nil)
        reloadLibrary()
    }

    public func renameNotebook(id: String, newTitle: String) {
        let cleaned = newTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return }
        if bridge.renameNotebook(id: id, newTitle: cleaned) {
            if activeNotebook?.id == id {
                activeNotebook?.title = cleaned
            }
            reloadLibrary()
            coordinator.notifyLibraryDidChange(from: self)
        }
    }

    public func togglePinNotebook(id: String, currentlyPinned: Bool) {
        if bridge.setNotebookPinned(id: id, pinned: !currentlyPinned) {
            if activeNotebook?.id == id {
                activeNotebook?.isPinned = !currentlyPinned
            }
            reloadLibrary()
            coordinator.notifyLibraryDidChange(from: self)
        }
    }

    public func moveNotebook(id: String, toFolderId folderId: String?) {
        if bridge.moveNotebook(id: id, folderId: folderId) {
            if activeNotebook?.id == id {
                activeNotebook?.folderId = folderId
            }
            reloadLibrary()
            coordinator.notifyLibraryDidChange(from: self)
        }
    }

    public func duplicateNotebook(id: String) {
        guard id != benchmarkRunner.benchmarkNotebookId else { return }
        if bridge.duplicateNotebook(id: id) != nil {
            reloadLibrary()
            coordinator.notifyLibraryDidChange(from: self)
        }
    }

    public func deleteNotebook(id: String) {
        if activeNotebook?.id == id {
            guard closeScratchPaper() else { return }
            writingStripView?.cancelActiveStrokeIfNeeded()
        }
        if bridge.deleteNotebook(id: id) {
            if !id.isEmpty { try? FileManager.default.removeItem(at: scratchDirectory(for: id)) }
            defaults.removeObject(forKey: Self.positionKey(id))
            if activeNotebook?.id == id {
                cancelPencilLatencyRecording()
                isWritingStripVisible = false
                isWritingStripStrokeActive = false
                canvasView?.updateWritingStripTargetRect(nil, pageId: nil)
                activeNotebook = nil
                restoreWritingControls()
            }
            coordinator.pruneOrphanedPDFs(using: bridge)
            reloadLibrary()
            coordinator.notifyLibraryDidChange(from: self)
        }
    }

    public func createFolder(name: String) {
        let cleaned = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return }
        if bridge.createFolder(name: cleaned) != nil {
            reloadLibrary()
            coordinator.notifyLibraryDidChange(from: self)
        }
    }

    public func deleteFolder(id: String) {
        if bridge.deleteFolder(id: id) {
            if case .folder(let activeId) = activeFilter, activeId == id {
                activeFilter = .allNotes
            }
            reloadLibrary()
            coordinator.notifyLibraryDidChange(from: self)
        }
    }

    public func createAndAttachTag(name: String, toNotebookId notebookId: String) {
        let cleaned = name.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: "#", with: "")
        guard !cleaned.isEmpty else { return }
        if let existing = tags.first(where: { $0.name.caseInsensitiveCompare(cleaned) == .orderedSame }) {
            _ = bridge.addTag(notebookId: notebookId, tagId: existing.id)
        } else if let tagId = bridge.createTag(name: cleaned) {
            _ = bridge.addTag(notebookId: notebookId, tagId: tagId)
        }
        reloadLibrary()
        if activeNotebook?.id == notebookId {
            activeNotebook = bridge.getNotebookDetail(id: notebookId)
        }
        coordinator.notifyLibraryDidChange(from: self)
    }

    public func toggleTag(_ tag: TagItem, onNotebook notebook: NotebookItem) {
        let hasTag = notebook.tags.contains(where: { $0.id == tag.id })
        if hasTag {
            _ = bridge.removeTag(notebookId: notebook.id, tagId: tag.id)
        } else {
            _ = bridge.addTag(notebookId: notebook.id, tagId: tag.id)
        }
        reloadLibrary()
        coordinator.notifyLibraryDidChange(from: self)
    }

    // MARK: - Page Management

    /// Lightweight mid-scroll page indicator update with zero SQLite I/O or thumbnail churn.
    public func updateVisiblePageIndexDuringScroll(index: Int) {
        guard let nb = activeNotebook, nb.pages.indices.contains(index), index != activePageIndex else {
            return
        }
        activePageIndex = index
        if lassoSelectedCount != 0 {
            lassoSelectedCount = 0
        }
        if lassoSelectionScreenRect != nil {
            lassoSelectionScreenRect = nil
        }
    }

    func canPreviewEraser(on pageId: String) -> Bool {
        !isMainCanvasStrokeActive && !isWritingStripStrokeActive &&
            openedBridgePageId == pageId && activePage?.id == pageId
    }

    /// A scrolling surface can display a new page before the engine has switched to it.
    @discardableResult
    public func commitActivePageOpenIfNeeded(for expectedPageId: String? = nil) -> Bool {
        guard !isMainCanvasStrokeActive, !isWritingStripStrokeActive,
              let page = activePage, expectedPageId == nil || page.id == expectedPageId else { return false }
        if openedBridgePageId == page.id { return true }
        enqueuePendingPageSave()
        guard bridge.openPage(id: page.id) else {
            showWhisper("Couldn’t open page. Try again.")
            return false
        }
        openedBridgePageId = page.id
        syncBrush()
        refreshUndoRedoState(markThumbnailDirty: false)
        return true
    }

    public func syncActivePageFromScroll(index: Int) {
        guard let nb = activeNotebook, nb.pages.indices.contains(index) else {
            return
        }
        let page = nb.pages[index]
        if index != activePageIndex {
            activePageIndex = index
        }
        if openedBridgePageId != page.id {
            commitActivePageOpenIfNeeded()
        }
        if lassoSelectedCount != 0 {
            lassoSelectedCount = 0
        }
        if lassoSelectionScreenRect != nil {
            lassoSelectionScreenRect = nil
        }
    }

    public func selectPage(at index: Int) {
        guard let nb = activeNotebook, nb.pages.indices.contains(index) else {
            return
        }
        let page = nb.pages[index]
        if index != activePageIndex || openedBridgePageId != page.id {
            writingStripView?.cancelActiveStrokeIfNeeded()
            activePageIndex = index
            commitActivePageOpenIfNeeded()
            lassoSelectedCount = 0
            lassoSelectionScreenRect = nil
        }
        canvasView?.scrollToPage(at: index, animated: true)
    }

    func extendRightMargin() {
        guard var notebook = activeNotebook, var page = activePage,
              commitActivePageOpenIfNeeded(for: page.id) else { return }
        let added = min(288, 14_400 - page.canvasWidthPoints)
        guard added > 0 else {
            showWhisper("Page at maximum width. Add a new page for more room.")
            return
        }
        page.rightMarginPoints += added
        guard bridge.extendRightMargin(pageId: page.id, to: page.rightMarginPoints) else {
            showWhisper("Couldn’t extend the page. Try again.")
            return
        }
        notebook.pages[activePageIndex] = page
        activeNotebook = notebook
        canvasView?.updateDocument(pages: notebook.pages, activePage: page)
        canvasView?.revealRightMargin(addedWidth: CGFloat(added))
        markThumbnailsDirty(pageId: page.id)
        if !isScratchPaper {
            coordinator.notifyLibraryDidChange(from: self)
        }
    }

    public func addPageFromPullGesture() {
        guard let nb = activeNotebook else { return }
        let lastPage = nb.pages.last
        let resolvedSurface: NotatorTokens.PaperSurface
        let resolvedTemplate: NotatorTokens.PaperTemplate
        if let lastPage, !lastPage.isOriginalPDF {
            resolvedSurface = lastPage.paperSurface
            resolvedTemplate = lastPage.template
        } else {
            resolvedSurface = .warmAlabaster
            resolvedTemplate = .dotted
        }
        let resolvedWidth = lastPage?.widthPoints ?? 612
        let resolvedHeight = lastPage?.heightPoints ?? 792

        guard bridge.addPage(
            notebookId: nb.id,
            surface: resolvedSurface,
            template: resolvedTemplate,
            widthPt: resolvedWidth,
            heightPt: resolvedHeight
        ) != nil else { return }

        writingStripView?.cancelActiveStrokeIfNeeded()
        enqueuePendingPageSave()
        pullToAddProgress = 0
        isPullToAddArmed = false

        if let refreshed = bridge.getNotebookDetail(id: nb.id) {
            activeNotebook = refreshed
            let nextIndex = max(0, refreshed.pages.count - 1)
            activePageIndex = nextIndex
            if commitActivePageOpenIfNeeded() {
                lassoSelectedCount = 0
                lassoSelectionScreenRect = nil
                canvasView?.scrollToPage(at: nextIndex, animated: true)
                showWhisper("Page \(nextIndex + 1)")
            }
        }
        reloadLibrary()
        if !isScratchPaper {
            coordinator.notifyLibraryDidChange(from: self)
        }
    }

    public func addPageToActiveNotebook(
        surface: NotatorTokens.PaperSurface? = nil,
        template: NotatorTokens.PaperTemplate? = nil,
        widthPt: Float? = nil,
        heightPt: Float? = nil
    ) {
        guard let nb = activeNotebook else { return }
        let fallbackPage = activePage ?? nb.pages.last
        let paper = fallbackPage?.isOriginalPDF == true ? nil : fallbackPage
        let resolvedSurface = surface ?? paper?.paperSurface ?? .warmAlabaster
        let resolvedTemplate = template ?? paper?.template ?? .dotted
        let resolvedWidth = widthPt ?? fallbackPage?.widthPoints ?? 612
        let resolvedHeight = heightPt ?? fallbackPage?.heightPoints ?? 792
        guard bridge.addPage(
            notebookId: nb.id,
            surface: resolvedSurface,
            template: resolvedTemplate,
            widthPt: resolvedWidth,
            heightPt: resolvedHeight
        ) != nil else { return }
        writingStripView?.cancelActiveStrokeIfNeeded()
        enqueuePendingPageSave()
        if let refreshed = bridge.getNotebookDetail(id: nb.id) {
            activeNotebook = refreshed
            let nextIndex = max(0, refreshed.pages.count - 1)
            activePageIndex = nextIndex
            if commitActivePageOpenIfNeeded() {
                lassoSelectedCount = 0
                lassoSelectionScreenRect = nil
                canvasView?.scrollToPage(at: nextIndex, animated: true)
            }
        }
        reloadLibrary()
        if !isScratchPaper {
            coordinator.notifyLibraryDidChange(from: self)
        }
    }

    func finishPaperReveal() {
        canvasView?.finishPaperReveal()
        writingStripView?.finishPaperReveal()
    }

    public func updateActivePageAppearance(
        surface: NotatorTokens.PaperSurface? = nil,
        template: NotatorTokens.PaperTemplate? = nil,
        allPages: Bool = false
    ) {
        guard var nb = activeNotebook, let current = activePage,
              commitActivePageOpenIfNeeded(for: current.id) else { return }
        let saved = allPages
            ? bridge.setNotebookAppearance(id: nb.id, surface: surface, template: template)
            : bridge.setPageAppearance(
                id: current.id, surface: surface ?? current.paperSurface, template: template ?? current.template
            )
        guard saved else {
            showWhisper("Couldn’t save paper changes. Try again.")
            return
        }

        if let surface, !isWritingStripStrokeActive, !isMainCanvasStrokeActive {
            let now = CACurrentMediaTime()
            canvasView?.beginPaperReveal(to: surface, allPages: allPages, at: now)
            writingStripView?.beginPaperReveal(to: surface, at: now)
        } else {
            finishPaperReveal()
        }
        for index in nb.pages.indices where allPages || index == activePageIndex {
            if let surface { nb.pages[index].paperSurface = surface }
            if let template { nb.pages[index].template = template }
        }
        activeNotebook = nb
        syncBrush()
        if let page = activePage {
            canvasView?.updateDocument(pages: nb.pages, activePage: page)
            writingStripView?.syncFromStore(page: page, toolSettings: toolSettings,
                                            isAutoAdvanceEnabled: writingStripAutoAdvance, targetZoom: writingStripZoom)
        }
        markThumbnailsDirty(pageId: allPages ? nil : current.id)
        reloadLibrary()
        if !isScratchPaper {
            coordinator.notifyLibraryDidChange(from: self)
        }
    }

    public func clearActivePage() {
        guard commitActivePageOpenIfNeeded() else { return }
        let dirty = bridge.clearPage()
        agentShare?.publish()
        flushPendingPageSave(force: true)
        canvasView?.invalidateDirtyRect(dirty, pageId: activePage?.id)
        writingStripView?.requestRedraw()
        markThumbnailsDirty(pageId: activePage?.id)
        refreshUndoRedoState()
    }

    // MARK: - PDF Import

    public func importPDFAsNewNotebook(from url: URL) {
        isImportingPDF = true
        pdfImportError = nil
        defer { isImportingPDF = false }

        do {
            let info = try PDFDocumentStore.shared.importPDF(from: url)
            guard let firstSize = info.pageSizes.first else {
                if info.wasNewlyCreated {
                    PDFDocumentStore.shared.deleteAsset(assetId: info.assetId)
                }
                pdfImportError = PDFDocumentStoreError.emptyDocument(url).localizedDescription
                showWhisper("PDF import failed")
                return
            }

            let targetFolder: String? = if case .folder(let fid) = activeFilter {
                fid
            } else {
                nil
            }

            guard let newId = bridge.createNotebookWithSize(
                title: info.title,
                folderId: targetFolder,
                surface: .purePaper,
                template: .blank,
                widthPt: Float(firstSize.width),
                heightPt: Float(firstSize.height)
            ),
            let firstPageId = bridge.getNotebookDetail(id: newId)?.pages.first?.id else {
                if info.wasNewlyCreated {
                    PDFDocumentStore.shared.deleteAsset(assetId: info.assetId)
                }
                pdfImportError = bridge.lastError() ?? "Could not create notebook for PDF."
                showWhisper("PDF import failed")
                return
            }

            _ = bridge.upsertPDFAsset(
                assetId: info.assetId,
                sha256: info.sha256,
                byteSize: info.byteSize,
                pageCount: Int32(info.pageSizes.count),
                localState: 2
            )
            _ = bridge.setPagePDFBackground(
                pageId: firstPageId,
                pdfAssetId: info.assetId,
                pdfPageIndex: 0
            )

            for pageIdx in 1..<info.pageSizes.count {
                let size = info.pageSizes[pageIdx]
                _ = bridge.addPageWithPDF(
                    notebookId: newId,
                    surface: .purePaper,
                    template: .blank,
                    widthPt: Float(size.width),
                    heightPt: Float(size.height),
                    pdfAssetId: info.assetId,
                    pdfPageIndex: Int32(pageIdx)
                )
            }

            reloadLibrary()
            openNotebook(id: newId)
            coordinator.notifyLibraryDidChange(from: self)
            let count = info.pageSizes.count
            showWhisper(count == 1 ? "Imported 1 page" : "Imported \(count) pages")
        } catch {
            pdfImportError = error.localizedDescription
            Self.logger.error("PDF import failed: \(error.localizedDescription, privacy: .public)")
            showWhisper("PDF import failed")
        }
    }

    public func appendPDFPagesToActiveNotebook(from url: URL) {
        guard let nb = activeNotebook else { return }
        isImportingPDF = true
        pdfImportError = nil
        defer { isImportingPDF = false }

        do {
            let info = try PDFDocumentStore.shared.importPDF(from: url)
            guard !info.pageSizes.isEmpty else {
                if info.wasNewlyCreated {
                    PDFDocumentStore.shared.deleteAsset(assetId: info.assetId)
                }
                pdfImportError = PDFDocumentStoreError.emptyDocument(url).localizedDescription
                showWhisper("PDF import failed")
                return
            }

            let firstAppendedIndex = nb.pages.count
            flushPendingPageSave(force: true)
            _ = bridge.upsertPDFAsset(
                assetId: info.assetId,
                sha256: info.sha256,
                byteSize: info.byteSize,
                pageCount: Int32(info.pageSizes.count),
                localState: 2
            )

            for (pageIdx, size) in info.pageSizes.enumerated() {
                _ = bridge.addPageWithPDF(
                    notebookId: nb.id,
                    surface: .purePaper,
                    template: .blank,
                    widthPt: Float(size.width),
                    heightPt: Float(size.height),
                    pdfAssetId: info.assetId,
                    pdfPageIndex: Int32(pageIdx)
                )
            }

            if let refreshed = bridge.getNotebookDetail(id: nb.id) {
                activeNotebook = refreshed
                let targetIndex = min(firstAppendedIndex, max(0, refreshed.pages.count - 1))
                activePageIndex = targetIndex
                guard commitActivePageOpenIfNeeded() else {
                    reloadLibrary()
                    return
                }
                lassoSelectedCount = 0
                lassoSelectionScreenRect = nil
                canvasView?.scrollToPage(at: targetIndex, animated: true)
            }
            reloadLibrary()
            coordinator.notifyLibraryDidChange(from: self)
            let count = info.pageSizes.count
            showWhisper(count == 1 ? "Added 1 PDF page" : "Added \(count) PDF pages")
        } catch {
            pdfImportError = error.localizedDescription
            Self.logger.error("PDF append failed: \(error.localizedDescription, privacy: .public)")
            showWhisper("PDF import failed")
        }
    }

    // MARK: - Tool Selection, Undo / Redo & Gestures

    func beginTemporaryEraser() {
        guard !isBenchmarkRunning, !isUsingTemporaryEraser, !isWritingStripStrokeActive,
              scratchPaper?.isMainCanvasStrokeActive != true,
              canvasView?.hasActiveTouch == false, activePopover == .none,
              !isSqueezePaletteVisible, activePage != nil,
              [.pen, .pencil, .highlighter].contains(savedToolSettings.activeTool) else { return }
        setEraserHold(.held)
    }

    func endTemporaryEraser() {
        guard isUsingTemporaryEraser else { return }
        if isMainCanvasStrokeActive || isWritingStripStrokeActive || scratchPaper?.isMainCanvasStrokeActive == true {
            eraserHold = .finishingStroke
        } else {
            setEraserHold(.idle)
        }
    }

    func finishTemporaryEraserStroke() {
        if let scratchOwner {
            scratchOwner.finishTemporaryEraserStroke()
            return
        }
        if eraserHold == .finishingStroke { endTemporaryEraser() }
    }

    private func setEraserHold(_ state: EraserHold) {
        eraserHold = state
        scratchPaper?.setEraserHold(state)
        // The next Pencil event can arrive before SwiftUI updates either surface.
        canvasView?.toolSettings = toolSettings
        writingStripView?.toolSettings = toolSettings
        syncBrush()
    }

    func beginSpaceInsertion() {
        guard toolSettings.activeTool == .lasso, let page = activePage, !page.hasPDFBackground,
              commitActivePageOpenIfNeeded(for: page.id) else { return }
        activePopover = .none
        bridge.lassoClear()
        lassoSelectedCount = 0
        lassoSelectionScreenRect = nil
        canvasView?.requestRedraw()
        writingStripView?.requestRedraw()
        transientWhisper = nil
        spaceInsertionPageID = page.id
    }

    func insertSpace(at point: CGPoint, on pageID: String) {
        guard let expected = spaceInsertionPageID else { return }
        spaceInsertionPageID = nil
        guard expected == pageID, let page = activePage, page.id == expected,
              !page.hasPDFBackground, (0..<CGFloat(page.canvasWidthPoints)).contains(point.x),
              (0..<CGFloat(page.heightPoints)).contains(point.y) else { return }
        guard commitActivePageOpenIfNeeded(for: expected) else { return }
        let dirty = bridge.insertSpace(on: page, at: Float(point.y))
        guard !dirty.isEmpty else {
            showWhisper(bridge.lastError() ?? "Couldn’t insert space.")
            return
        }
        canvasView?.invalidateDirtyRect(dirty, pageId: expected)
        writingStripView?.requestRedraw()
        refreshUndoRedoState()
        scheduleDebouncedPageSave()
        selectTool(toolSettings.previousDrawingTool)
    }

    func chooseSqueezeTool(_ tool: ToolKind) {
        isSqueezePaletteVisible = false
        if toolSettings.activeTool != tool || spaceInsertionPageID != nil {
            selectTool(tool)
        }
    }

    public func selectTool(_ tool: ToolKind) {
        guard !isUsingTemporaryEraser else { return }
        if spaceInsertionPageID != nil {
            spaceInsertionPageID = nil
            if tool == .lasso { return }
        }
        if toolSettings.activeTool == tool {
            // Tap already-active tool -> toggle compact anchored popover (zero extra chrome rows)
            if case .toolSettings(let openTool) = activePopover, openTool == tool {
                activePopover = .none
            } else {
                activePopover = .toolSettings(tool)
            }
            return
        }

        if tool != .eraser && tool != .lasso {
            toolSettings.previousDrawingTool = tool
        }
        if toolSettings.activeTool == .lasso {
            bridge.lassoClear()
            lassoSelectedCount = 0
            lassoSelectionScreenRect = nil
        }
        toolSettings.activeTool = tool
        activePopover = .none
        syncBrush()
    }

    public func toggleToolAndEraser() {
        guard !isUsingTemporaryEraser else { return }
        if toolSettings.activeTool == .eraser {
            toolSettings.activeTool = toolSettings.previousDrawingTool
        } else {
            toolSettings.previousDrawingTool = toolSettings.activeTool
            toolSettings.activeTool = .eraser
        }
        activePopover = .none
        syncBrush()
    }

    public func autoDeselectEraserIfNeeded() {
        guard toolSettings.activeTool == .eraser && toolSettings.eraserAutoDeselect else { return }
        toolSettings.activeTool = toolSettings.previousDrawingTool
        activePopover = .none
        syncBrush()
    }

    public func selectQuickColorSlot(_ slot: Int, opensPalette: Bool = true) {
        guard !isUsingTemporaryEraser, (0..<3).contains(slot) else { return }
        let isAlreadySelected = toolSettings.selectedQuickColorSlot == slot
        if opensPalette && isAlreadySelected && toolSettings.activeTool != .eraser && toolSettings.activeTool != .lasso {
            if case .colorPalette(let openSlot) = activePopover, openSlot == slot {
                activePopover = .none
            } else {
                activePopover = .colorPalette(slotIndex: slot)
            }
            return
        }

        if toolSettings.activeTool == .eraser || toolSettings.activeTool == .lasso {
            if toolSettings.activeTool == .lasso {
                bridge.lassoClear()
                lassoSelectedCount = 0
                lassoSelectionScreenRect = nil
            }
            toolSettings.activeTool = toolSettings.previousDrawingTool == .pencil ? .pencil : .pen
        }

        toolSettings.selectedQuickColorSlot = slot
        if toolSettings.activeTool == .highlighter {
            toolSettings.selectedHighlighterIndex = min(slot, NotatorTokens.highlighterSwatches.count - 1)
        } else {
            toolSettings.customInkRGBA8 = nil
            if toolSettings.quickInkIndices.indices.contains(slot) {
                toolSettings.selectedInkSwatchIndex = toolSettings.quickInkIndices[slot]
            }
            if toolSettings.activeTool == .pen {
                toolSettings.activePenPresetIndex = nil
            }
        }
        activePopover = .none
        syncBrush()
    }

    public func selectQuickSizeSlot(_ slot: Int) {
        guard !isUsingTemporaryEraser, (0..<3).contains(slot) else { return }
        if toolSettings.selectedQuickSizeSlot == slot {
            if case .sizeSlider(let openSlot) = activePopover, openSlot == slot {
                activePopover = .none
            } else {
                activePopover = .sizeSlider(slotIndex: slot)
            }
            return
        }
        toolSettings.selectedQuickSizeSlot = slot
        if toolSettings.activeTool == .pen {
            toolSettings.activePenPresetIndex = nil
        }
        activePopover = .none
        syncBrush()
    }

    // MARK: - Ruler & Per-Tool Presets

    public func toggleRuler() {
        toolSettings.isRulerVisible.toggle()
        canvasView?.updateRulerVisibility(toolSettings.isRulerVisible)
    }

    // MARK: - Magnified Handwriting Strip

    public func setWritingStripVisible(_ visible: Bool) {
        guard isWritingStripVisible != visible else { return }
        if visible && !closeScratchPaper() { return }
        if !visible {
            writingStripView?.cancelActiveStrokeIfNeeded()
            isWritingStripStrokeActive = false
            canvasView?.updateWritingStripTargetRect(nil, pageId: nil)
        }
        isWritingStripVisible = visible
    }

    public func toggleWritingStrip() {
        setWritingStripVisible(!isWritingStripVisible)
    }

    public func setWritingStripAutoAdvance(_ enabled: Bool) {
        guard writingStripAutoAdvance != enabled else { return }
        writingStripAutoAdvance = enabled
    }

    public func cycleWritingStripZoom() {
        writingStripZoom = WritingStripState.nextPresetZoom(after: writingStripZoom)
    }

    func updateWritingStripZoomFromPinch(_ zoom: CGFloat) {
        let clamped = WritingStripState.clampedZoom(zoom)
        if abs(writingStripZoom - clamped) > 0.01 {
            writingStripZoom = clamped
        }
    }

    public func writingStripStepBackward() {
        writingStripView?.stepHorizontal(direction: -1)
    }

    public func writingStripStepForward() {
        writingStripView?.stepHorizontal(direction: 1)
    }

    public func writingStripReturnToNextLine() {
        writingStripView?.returnToNextLine()
    }

    func savedWritingStripOrigin(for pageId: String) -> CGPoint? {
        writingStripOriginByPageId[pageId]
    }

    func saveWritingStripOrigin(_ origin: CGPoint, for pageId: String) {
        writingStripOriginByPageId[pageId] = origin
    }

    func notifyWritingStripTargetRectChanged(
        _ pageRect: CGRect?,
        pageId: String?,
        ensureVisibleOnMainCanvas: Bool = false
    ) {
        canvasView?.updateWritingStripTargetRect(pageRect, pageId: pageId)
        if ensureVisibleOnMainCanvas, let pageRect {
            canvasView?.ensureActivePageRectVisible(pageRect, animated: true)
        }
    }

    func applyWritingStripTargetDragDelta(_ deltaPage: CGPoint, finished: Bool) {
        writingStripView?.applyExternalPageDelta(deltaPage, finished: finished)
    }

    func notifyWritingStripContentChanged() {
        writingStripView?.requestRedraw()
    }

    func writingStripHoverLocation(in targetView: UIView) -> CGPoint? {
        writingStripView?.activeHoverLocation(in: targetView)
    }

    public func clearLassoSelection() {
        bridge.lassoClear()
        lassoSelectedCount = 0
        lassoSelectionScreenRect = nil
        canvasView?.requestRedraw()
        writingStripView?.requestRedraw()
    }

    func handleWritingStripStrokeBegan() {
        spaceInsertionPageID = nil
        isWritingStripStrokeActive = true
        canvasView?.setStrokeActive(true)
        canvasView?.requestRedraw()
    }

    func handleWritingStripStrokeMoved() {
        canvasView?.requestRedraw()
    }

    func handleWritingStripLiveCommittedUpdate(dirtyRect: NotatorRect, pageId: String) {
        canvasView?.invalidateDirtyRect(dirtyRect, pageId: pageId)
    }

    func handleWritingStripEstimatedUpdate(dirtyRect: NotatorRect, committedChanged: Bool) {
        if committedChanged {
            canvasView?.handleCommittedDirtyRect(dirtyRect, deferIfStrokeActive: true)
        } else {
            canvasView?.requestRedraw()
        }
    }

    func handleWritingStripStrokeEnded(dirtyRect: NotatorRect, committedChanged: Bool, pageId: String) {
        isWritingStripStrokeActive = false
        finishTemporaryEraserStroke()
        canvasView?.setStrokeActive(false)
        if committedChanged {
            canvasView?.commitStrokeDirtyRect(dirtyRect, canFastStamp: false, pageId: pageId)
            scheduleDebouncedPageSave()
        } else {
            canvasView?.requestRedraw()
            resumePendingPageSaveIfNeeded()
        }
        refreshUndoRedoState()
        if toolSettings.activeTool == .lasso {
            canvasView?.refreshLassoBoundsOverlay()
        }
    }

    func handleWritingStripStrokeCancelled(dirtyRect: NotatorRect, pageId: String) {
        isWritingStripStrokeActive = false
        finishTemporaryEraserStroke()
        canvasView?.setStrokeActive(false)
        canvasView?.invalidateDirtyRect(dirtyRect, pageId: pageId)
        resumePendingPageSaveIfNeeded()
    }

    public func applyPenPreset(at index: Int) {
        guard !isUsingTemporaryEraser, toolSettings.penPresets.indices.contains(index) else { return }
        if toolSettings.activeTool == .lasso {
            bridge.lassoClear()
            lassoSelectedCount = 0
            lassoSelectionScreenRect = nil
        }
        toolSettings.applyPenPreset(at: index)
        activePopover = .none
        syncBrush()
    }

    public func saveCurrentAsPenPreset(at index: Int) {
        guard toolSettings.penPresets.indices.contains(index) else { return }
        toolSettings.saveCurrentAsPenPreset(at: index)
        showWhisper("Saved preset")
    }

    public func syncBrush() {
        let surface = activePage?.paperSurface ?? .warmAlabaster
        bridge.setBrush(toolSettings.toCBrushConfig(for: surface))
    }

    public func performUndo(showWhisperIfHidden: Bool = false) {
        guard commitActivePageOpenIfNeeded(), bridge.canUndo() else { return }
        let dirty = bridge.undo()
        scheduleDebouncedPageSave()
        if lassoSelectedCount != 0 || lassoSelectionScreenRect != nil {
            lassoSelectedCount = 0
            lassoSelectionScreenRect = nil
            canvasView?.refreshLassoBoundsOverlay()
        }
        canvasView?.invalidateDirtyRect(dirty, pageId: activePage?.id)
        writingStripView?.requestRedraw()
        refreshUndoRedoState()
        if showWhisperIfHidden && (focusMode || isChromeAutoFaded) {
            showWhisper("Undo")
        }
    }

    public func performRedo(showWhisperIfHidden: Bool = false) {
        guard commitActivePageOpenIfNeeded(), bridge.canRedo() else { return }
        let dirty = bridge.redo()
        scheduleDebouncedPageSave()
        if lassoSelectedCount != 0 || lassoSelectionScreenRect != nil {
            lassoSelectedCount = 0
            lassoSelectionScreenRect = nil
            canvasView?.refreshLassoBoundsOverlay()
        }
        canvasView?.invalidateDirtyRect(dirty, pageId: activePage?.id)
        writingStripView?.requestRedraw()
        refreshUndoRedoState()
        if showWhisperIfHidden && (focusMode || isChromeAutoFaded) {
            showWhisper("Redo")
        }
    }

    public func deleteLassoSelection() {
        guard commitActivePageOpenIfNeeded() else { return }
        let dirty = bridge.lassoDeleteSelected()
        scheduleDebouncedPageSave()
        lassoSelectedCount = 0
        lassoSelectionScreenRect = nil
        canvasView?.invalidateDirtyRect(dirty, pageId: activePage?.id)
        canvasView?.refreshLassoBoundsOverlay()
        writingStripView?.requestRedraw()
        refreshUndoRedoState()
    }

    public func recolorLassoSelection(swatchIndex: Int) {
        guard NotatorTokens.inkSwatches.indices.contains(swatchIndex), commitActivePageOpenIfNeeded() else { return }
        let surface = activePage?.paperSurface ?? .warmAlabaster
        let rgba = NotatorTokens.inkSwatches[swatchIndex].rgbaFloat(for: surface, alpha: -1.0)
        // Pass a = -1.0 so Rust lasso_recolor preserves each stroke's existing alpha (e.g. highlighter translucency).
        let dirty = bridge.lassoRecolor(r: rgba.x, g: rgba.y, b: rgba.z, a: -1.0)
        scheduleDebouncedPageSave()
        canvasView?.invalidateDirtyRect(dirty, pageId: activePage?.id)
        writingStripView?.requestRedraw()
        refreshUndoRedoState()
    }

    public func copyLassoSelection() {
        guard commitActivePageOpenIfNeeded() else { return }
        let count = bridge.lassoCopy()
        lassoHasClipboard = bridge.lassoHasClipboard()
        guard count > 0 else { return }
        showWhisper(count == 1 ? "Copied 1 stroke" : "Copied \(count) strokes")
    }

    public func duplicateLassoSelection() {
        guard commitActivePageOpenIfNeeded() else { return }
        let dirty = bridge.lassoDuplicate(offsetX: 22, offsetY: 22)
        scheduleDebouncedPageSave()
        lassoSelectedCount = bridge.lassoSelectedCount()
        canvasView?.invalidateDirtyRect(dirty, pageId: activePage?.id)
        canvasView?.refreshLassoBoundsOverlay()
        writingStripView?.requestRedraw()
        refreshUndoRedoState()
    }

    public func pasteLassoAtViewportCenter() {
        guard commitActivePageOpenIfNeeded() else { return }
        guard bridge.lassoHasClipboard() else {
            lassoHasClipboard = false
            return
        }
        if toolSettings.activeTool != .lasso {
            if toolSettings.activeTool != .eraser {
                toolSettings.previousDrawingTool = toolSettings.activeTool
            }
            toolSettings.activeTool = .lasso
            syncBrush()
        }
        let pt = canvasView?.viewportCenterInActivePage() ?? CGPoint(x: 306, y: 396)
        let dirty = bridge.lassoPaste(centerX: Float(pt.x), centerY: Float(pt.y))
        scheduleDebouncedPageSave()
        lassoSelectedCount = bridge.lassoSelectedCount()
        canvasView?.invalidateDirtyRect(dirty, pageId: activePage?.id)
        canvasView?.refreshLassoBoundsOverlay()
        writingStripView?.requestRedraw()
        refreshUndoRedoState()
    }

    // MARK: - Ordered Background Autosave & Flush Barriers

    private static let autosaveDebounceNanoseconds: UInt64 = 150_000_000 // 150ms coalescing window
    private static let autosaveMaxWaitSeconds: TimeInterval = 0.75

    private func registerLifecycleSaveObservers() {
        let center = NotificationCenter.default
        let lifecycleNotifications: [Notification.Name] = [
            UIApplication.didEnterBackgroundNotification,
            UIApplication.willTerminateNotification,
        ]
        for name in lifecycleNotifications {
            let token = center.addObserver(forName: name, object: nil, queue: nil) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.handleSceneBackgrounding()
                }
            }
            lifecycleObserverBox.add(token)
        }
    }

    /// Flushes all pending edits and truncates the SQLite WAL cleanly under a background task assertion.
    public func handleSceneBackgrounding() {
        spaceInsertionPageID = nil
        endTemporaryEraser()
        if isScratchPaper {
            saveWorkspacePreferences()
            flushPendingPageSave(force: true)
            scratchOwner?.mirrorOpenScratchPaperToMainDB()
            _ = bridge.checkpointStorage()
        } else {
            _ = coordinator.flushAndCheckpointWithBackgroundTask(for: bridge.databaseURL)
        }
    }

    /// Applies library metadata updates made by a sibling iPadOS window sharing the same SQLite DB.
    func handleSiblingLibraryChange() {
        guard !isScratchPaper else { return }
        reloadLibrary()
        guard let currentNb = activeNotebook else { return }
        if let refreshed = bridge.getNotebookDetail(id: currentNb.id) {
            activeNotebook = refreshed
            if !refreshed.pages.indices.contains(activePageIndex) {
                activePageIndex = max(0, refreshed.pages.count - 1)
            }
            if let page = activePage {
                canvasView?.updateDocument(pages: refreshed.pages, activePage: page)
            }
        } else {
            _ = closeScratchPaper()
            activeNotebook = nil
            openedBridgePageId = nil
            activePageIndex = 0
            restoreWritingControls()
        }
    }

    /// Reloads a page modified by a sibling iPadOS window without disrupting an active stroke
    /// or discarding unsaved local edits in this window.
    func handleSiblingPageSave(pageId: String) {
        guard !isScratchPaper else { return }
        PageThumbnailCache.shared.invalidate(pageId: pageId)
        thumbnailRevision &+= 1
        guard !isMainCanvasStrokeActive,
              !isWritingStripStrokeActive,
              !hasPendingPageSave,
              !bridge.hasPendingSaves() else { return }
        let reloaded = bridge.reloadCachedPage(id: pageId)
        canvasView?.invalidateAllTiles(pageId: pageId)
        writingStripView?.requestRedraw()
        if reloaded {
            refreshUndoRedoState(markThumbnailDirty: false)
        }
    }

    /// Flushes and closes this store's SQLite connections prior to a coordinated backup swap.
    func prepareForDatabaseSwap() {
        if isBenchmarkRunning { cancelBenchmark() }
        cancelPencilLatencyRecording()
        spaceInsertionPageID = nil
        endTemporaryEraser()
        writingStripView?.cancelActiveStrokeIfNeeded()
        _ = closeScratchPaper()
        rememberCanvasPosition()
        flushPendingPageSave(force: true)
        _ = bridge.checkpointStorage()
        openedBridgePageId = nil
        bridge.close()
    }

    /// Reopens SQLite connections and refreshes UI state after a coordinated backup swap.
    /// Returns `false` if the database could not be reopened so the coordinator can roll back.
    @discardableResult
    func recoverAfterDatabaseSwap() -> Bool {
        guard bridge.reopen(),
              bridge.isReady,
              bridge.referencedPDFAssetIDs() != nil else {
            return false
        }
        PageThumbnailCache.shared.invalidateAll()
        renderer?.pdfTextureCache.prunePages(keeping: [])
        canvasView?.invalidateAllTiles(pageId: nil)
        activeNotebook = nil
        activePageIndex = 0
        openedBridgePageId = nil
        lastSaveError = nil
        reloadLibrary()
        guard bridge.lastError() == nil else {
            return false
        }
        if let first = notebooks.first {
            openNotebook(id: first.id)
            return activeNotebook != nil && bridge.lastError() == nil
        } else {
            return createNotebook(title: "Untitled Note", surface: .warmAlabaster, template: .dotted) != nil
        }
    }

    /// Applies a CloudKit remote sync batch summary to this window's library and active canvas.
    func applyRemoteSyncSummary(_ summary: SyncApplySummaryDTO) {
        guard !isScratchPaper else { return }
        for pageId in summary.affectedPageIds {
            PageThumbnailCache.shared.invalidate(pageId: pageId)
            canvasView?.invalidateAllTiles(pageId: pageId)
            // Evict any stale neighbor-cached copy (and reload active page if clean & idle).
            if !isMainCanvasStrokeActive && !isWritingStripStrokeActive {
                _ = bridge.reloadCachedPage(id: pageId)
            }
        }
        if summary.libraryChanged || !summary.affectedNotebookIds.isEmpty {
            reloadLibrary()
        }
        if let replacedId = summary.replacedAutoBlankNotebookId,
           activeNotebook?.id == replacedId {
            activeNotebook = nil
            openedBridgePageId = nil
            if let first = notebooks.first {
                openNotebook(id: first.id)
            }
        } else if let current = activeNotebook {
            if let refreshed = bridge.getNotebookDetail(id: current.id) {
                activeNotebook = refreshed
                if !refreshed.pages.indices.contains(activePageIndex) {
                    activePageIndex = max(0, refreshed.pages.count - 1)
                }
                if let page = activePage {
                    canvasView?.updateDocument(pages: refreshed.pages, activePage: page)
                    if summary.affectedPageIds.contains(page.id) {
                        _ = bridge.reloadCachedPage(id: page.id)
                        writingStripView?.requestRedraw()
                        refreshUndoRedoState(markThumbnailDirty: false)
                    }
                    if let assetId = page.pdfAssetId {
                        coordinator.cloudSync.ensurePDFAssetAvailable(assetId: assetId)
                    }
                }
            } else {
                _ = closeScratchPaper()
                activeNotebook = nil
                openedBridgePageId = nil
                activePageIndex = 0
                restoreWritingControls()
            }
        }
        if !summary.conflictCopyPageIds.isEmpty {
            let count = summary.conflictCopyPageIds.count
            showWhisper(count == 1 ? "Saved a copy of conflicting edits" : "Saved \(count) copies of conflicting edits")
        }
        thumbnailRevision &+= 1
    }

    /// Invalidates cached PDF tiles after an on-demand CloudKit `PDFAsset` finishes downloading.
    func handlePDFAssetDownloaded(assetId: String) {
        guard !isScratchPaper, let nb = activeNotebook else { return }
        let matchingPages = nb.pages.filter { $0.pdfAssetId == assetId }
        guard !matchingPages.isEmpty else { return }
        for page in matchingPages {
            renderer?.pdfTextureCache.invalidatePage(page.id)
            canvasView?.invalidateAllTiles(pageId: page.id)
            PageThumbnailCache.shared.invalidate(pageId: page.id)
        }
        canvasView?.requestRedraw()
        writingStripView?.requestRedraw()
        thumbnailRevision &+= 1
    }

    /// Schedules a non-blocking snapshot handoff to the Rust background SQLite writer.
    /// Coalesces rapid pen lifts over a 150ms window with a 750ms max-wait bound so continuous
    /// writing stays durable without encoding or SQLite I/O on `@MainActor`.
    public func scheduleDebouncedPageSave() {
        agentShare?.markEdited()
        if isScratchPaper {
            hasUnmirroredLocalScratchEdits = true
        }
        if coordinator.cloudSync.hasBufferedRemoteChanges {
            Task { @MainActor [weak self] in
                self?.coordinator.cloudSync.flushBufferedRemoteChangesIfIdle()
            }
        }
        let now = ProcessInfo.processInfo.systemUptime
        hasPendingPageSave = true
        if firstDirtySaveUptime == nil {
            firstDirtySaveUptime = now
        }
        pendingSaveTask?.cancel()
        pendingSaveTask = nil

        if let first = firstDirtySaveUptime, now - first >= Self.autosaveMaxWaitSeconds {
            enqueueActivePageSaveNow()
            return
        }

        let debounceMs = Int64(Self.autosaveDebounceNanoseconds / 1_000_000)
        pendingSaveTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(debounceMs))
            guard let self, !Task.isCancelled, self.hasPendingPageSave else { return }
            self.enqueueActivePageSaveNow()
        }
    }

    /// Cancels the pending debounce timer when a new stroke begins, preserving dirty/max-wait state.
    public func cancelPendingPageSave() {
        pendingSaveTask?.cancel()
        pendingSaveTask = nil
    }

    /// Re-arms the debounced save timer if an earlier stroke left unsaved work and a subsequent
    /// gesture ended without mutating the page (e.g., cancelled stroke or empty eraser swipe).
    public func resumePendingPageSaveIfNeeded() {
        if coordinator.cloudSync.hasBufferedRemoteChanges {
            Task { @MainActor [weak self] in
                self?.coordinator.cloudSync.flushBufferedRemoteChangesIfIdle()
            }
        }
        guard hasPendingPageSave, pendingSaveTask == nil else { return }
        scheduleDebouncedPageSave()
    }

    /// Hands off the active page snapshot immediately to the background writer without blocking.
    public func enqueuePendingPageSave() {
        pendingSaveTask?.cancel()
        pendingSaveTask = nil
        guard hasPendingPageSave else { return }
        enqueueActivePageSaveNow()
    }

    /// Durable flush barrier: enqueues any dirty pages and blocks until all queued and in-flight
    /// background SQLite writes commit (used for export, close, clear, backgrounding, and exit).
    public func flushPendingPageSave(force: Bool = false) {
        pendingSaveTask?.cancel()
        pendingSaveTask = nil
        firstDirtySaveUptime = nil
        guard force || hasPendingPageSave || bridge.hasPendingSaves() else { return }
        if hasPendingPageSave { agentShare?.publish() }
        if isScratchPaper && (hasPendingPageSave || bridge.hasPendingSaves()) {
            hasUnmirroredLocalScratchEdits = true
        }
        hasPendingPageSave = false
        let ok = bridge.flushSaves()
        publishThumbnailInvalidation()
        if ok {
            lastPageSaveCompletedTime = CACurrentMediaTime()
            if lastSaveError != nil {
                lastSaveError = nil
            }
            if !isScratchPaper, let pageId = activePage?.id {
                coordinator.notifyPageDidSave(pageId: pageId, from: self)
            } else if isScratchPaper {
                scratchOwner?.mirrorOpenScratchPaperToMainDB()
            }
        } else {
            let err = bridge.lastSaveError() ?? bridge.lastError() ?? "Unknown autosave error"
            lastSaveError = err
            Self.logger.error("Durable page save flush failed: \(err, privacy: .public)")
            showWhisper("Save failed")
        }
    }

    private func enqueueActivePageSaveNow() {
        agentShare?.publish()
        pendingSaveTask?.cancel()
        pendingSaveTask = nil
        hasPendingPageSave = false
        firstDirtySaveUptime = nil
        let ok = bridge.enqueueActivePageSave()
        publishThumbnailInvalidation()
        if ok {
            lastPageSaveCompletedTime = CACurrentMediaTime()
            if !isScratchPaper {
                coordinator.cloudSync.notifyLocalChanges()
                if let pageId = activePage?.id,
                   coordinator.stores(for: bridge.databaseURL).count > 1 {
                    Task { @MainActor [weak self] in
                        try? await Task.sleep(for: .milliseconds(250))
                        guard let self, !self.isMainCanvasStrokeActive, !self.bridge.hasPendingSaves() else { return }
                        self.coordinator.notifyPageDidSave(pageId: pageId, from: self)
                    }
                }
            } else {
                Task { @MainActor [weak self] in
                    try? await Task.sleep(for: .milliseconds(400))
                    guard let self, !self.isMainCanvasStrokeActive, !self.bridge.hasPendingSaves() else { return }
                    self.scratchOwner?.mirrorOpenScratchPaperToMainDB()
                }
            }
        }
        if let err = bridge.lastSaveError() {
            lastSaveError = err
            Self.logger.error("Background page autosave failed: \(err, privacy: .public)")
        } else if !ok, activePage != nil {
            let err = bridge.lastError() ?? "Failed to enqueue page autosave"
            lastSaveError = err
            Self.logger.error("Failed to enqueue page autosave: \(err, privacy: .public)")
        } else if lastSaveError != nil {
            lastSaveError = nil
        }
    }

    private func publishThumbnailInvalidation() {
        guard hasUnpublishedThumbnailInvalidation else { return }
        hasUnpublishedThumbnailInvalidation = false
        thumbnailRevision &+= 1
    }

    public func refreshUndoRedoState(markThumbnailDirty: Bool = true) {
        let nextUndo = bridge.canUndo()
        let nextRedo = bridge.canRedo()
        if canUndo != nextUndo { canUndo = nextUndo }
        if canRedo != nextRedo { canRedo = nextRedo }
        if markThumbnailDirty {
            // Invalidate cached raster image silently without churning @Observable `thumbnailRevision`
            // on every pen lift while writing full-screen; published cleanly on 350ms idle pause or
            // immediately when a thumbnail surface (sidebar / Page Info / Library) is visible.
            if let pageId = activePage?.id {
                PageThumbnailCache.shared.invalidate(pageId: pageId)
            }
            if columnVisibility != .detailOnly || activePopover.isPageInfo || activeNotebook == nil {
                hasUnpublishedThumbnailInvalidation = false
                thumbnailRevision &+= 1
            } else {
                hasUnpublishedThumbnailInvalidation = true
            }
        }
    }

    public func markThumbnailsDirty(pageId: String? = nil) {
        hasUnpublishedThumbnailInvalidation = false
        thumbnailRevision &+= 1
        if let pageId {
            PageThumbnailCache.shared.invalidate(pageId: pageId)
        } else {
            PageThumbnailCache.shared.invalidateAll()
        }
    }

    /// Fast no-op-guarded popover dismissal so 120Hz canvas touches never trigger redundant `@Observable` writes.
    public func dismissPopoverIfNeeded() {
        scratchOwner?.dismissPopoverIfNeeded()
        if isSqueezePaletteVisible {
            isSqueezePaletteVisible = false
        }
        if activePopover != .none {
            activePopover = .none
        }
    }

    /// No-op-guarded auto-fade transition so mid-stroke moves never churn SwiftUI layout.
    public func setChromeAutoFaded(_ faded: Bool) {
        guard isChromeAutoFaded != faded else { return }
        isChromeAutoFaded = faded
    }

    public func handleCanvasStrokeActivity(isDrawing: Bool, nearChrome: Bool) {
        if isDrawing {
            dismissPopoverIfNeeded()
            if nearChrome && !isChromeAutoFaded {
                isChromeAutoFaded = true
            }
        }
    }

    public func wakeChromeFromTap() {
        if isSqueezePaletteVisible {
            isSqueezePaletteVisible = false
        }
        if activePopover != .none {
            activePopover = .none
            return
        }
        restoreWritingControls()
    }

    func restoreWritingControls() {
        setChromeAutoFaded(false)
        if focusMode { focusMode = false }
    }

    /// Suspended only while chrome is faded. Wait through brief pen lifts between letters.
    func restoreChromeAfterWriting() async {
        while isChromeAutoFaded {
            do { try await Task.sleep(for: .milliseconds(900)) } catch { return }
            guard !isMainCanvasStrokeActive, !isWritingStripStrokeActive,
                  !hasPendingPageSave, CACurrentMediaTime() - lastPageSaveCompletedTime > 0.65 else { continue }
            setChromeAutoFaded(false)
        }
    }

    public func toggleSqueezePalette(at viewLocation: CGPoint) {
        if isSqueezePaletteVisible {
            isSqueezePaletteVisible = false
        } else {
            squeezePaletteAnchor = viewLocation
            activePopover = .none
            isSqueezePaletteVisible = true
        }
    }

    func togglePencilPopover(_ popover: ActiveCanvasPopover) {
        isSqueezePaletteVisible = false
        activePopover = activePopover == popover ? .none : popover
    }

    public func setPreferredFitMode(_ mode: PreferredFitMode) {
        if preferredFitMode != mode {
            preferredFitMode = mode
        }
        if !isScratchPaper { defaults.set(mode.rawValue, forKey: Self.preferredFitModeDefaultsKey) }
    }

    public func resetZoom(animated: Bool = true) {
        setPreferredFitMode(.fitPage)
        canvasView?.resetZoomToFit(animated: animated)
    }

    public func fitPageWidth(animated: Bool = true) {
        setPreferredFitMode(.fitWidth)
        canvasView?.fitToWidth(animated: animated)
    }

    // MARK: - 120Hz On-Device Ink Benchmark Harness & Opt-In Pencil Latency Diagnostics

    public var activeFrameLoopLabel: String {
        if let canvasView,
           canvasView.inputLoopMode == inputLoopMode,
           tornDownSwappedCanvas !== canvasView {
            return canvasView.activeFrameLoopLabel
        }
        return inputLoopMode.displayName
    }

    private static func resolveInputLoopMode(_ mode: CanvasInputLoopMode) -> CanvasInputLoopMode {
        (mode == .uiUpdateLinkLowLatency && !CanvasInputLoopMode.isUIUpdateLinkSupportedByOS)
            ? .metalDisplayLink
            : mode
    }

    public func setInputLoopMode(_ mode: CanvasInputLoopMode) {
        guard !isPencilLatencyRecording, !isPencilLatencyFinalizing, !isBenchmarkRunning else { return }
        pendingPencilLatencyStart = nil
        applyInputLoopMode(Self.resolveInputLoopMode(mode))
    }

    /// Switches input loop mode and starts Pencil latency recording on the matching canvas.
    /// When SwiftUI swaps the canvas (`isSwappedOnInputModeChange == true`), recording defers
    /// until the newly created canvas for the requested mode attaches so the recorder binds to
    /// the new canvas and captures its fresh `activeFrameLoopLabel`.
    public func switchInputLoopModeAndStartPencilLatencyRecording(to mode: CanvasInputLoopMode) {
        guard !isBenchmarkRunning, !isPencilLatencyRecording, !isPencilLatencyFinalizing else { return }
        let resolved = Self.resolveInputLoopMode(mode)

        activePopover = .none
        isSqueezePaletteVisible = false
        latestPencilLatencyReport = nil

        guard activePage != nil, let currentCanvas = canvasView else {
            pendingPencilLatencyStart = nil
            applyInputLoopMode(resolved)
            return
        }

        let modeWillChange = inputLoopMode != resolved
        let currentCanvasIsPendingSwap = currentCanvas.isSwappedOnInputModeChange &&
            (modeWillChange ||
             currentCanvas.inputLoopMode != resolved ||
             tornDownSwappedCanvas === currentCanvas)

        if modeWillChange {
            applyInputLoopMode(resolved)
        } else {
            defaults.set(resolved.rawValue, forKey: Self.inputLoopModeDefaultsKey)
            if !currentCanvas.isSwappedOnInputModeChange && currentCanvas.inputLoopMode != resolved {
                currentCanvas.setInputLoopMode(resolved)
            }
        }

        if currentCanvasIsPendingSwap {
            pendingPencilLatencyStart = PendingPencilLatencyStart(
                requestedMode: resolved,
                outgoingCanvas: currentCanvas
            )
            return
        }

        pendingPencilLatencyStart = nil
        beginPencilLatencyRecording(on: currentCanvas, requestedMode: resolved)
    }

    public func startPencilLatencyRecording() {
        guard !isBenchmarkRunning, !isPencilLatencyRecording, !isPencilLatencyFinalizing,
              activePage != nil, let canvasView else { return }
        activePopover = .none
        isSqueezePaletteVisible = false
        latestPencilLatencyReport = nil

        if canvasView.isSwappedOnInputModeChange &&
            (canvasView.inputLoopMode != inputLoopMode || tornDownSwappedCanvas === canvasView) {
            pendingPencilLatencyStart = PendingPencilLatencyStart(
                requestedMode: inputLoopMode,
                outgoingCanvas: canvasView
            )
            return
        }

        pendingPencilLatencyStart = nil
        beginPencilLatencyRecording(on: canvasView, requestedMode: inputLoopMode)
    }

    public func stopPencilLatencyRecording() {
        guard isPencilLatencyRecording, let recorder = activePencilLatencyRecorder else { return }
        isPencilLatencyRecording = false
        isPencilLatencyFinalizing = true
        // Stop accepting new frames immediately while keeping `onFramePresented` wired for in-flight drawables.
        detachPencilLatencyRecorderFromCanvas()
        renderer?.onFramePresented = recorder.makePresentedCallback

        pencilLatencyFinalizeTask?.cancel()
        pencilLatencyFinalizeTask = Task { @MainActor [weak self] in
            // Allow final in-flight drawable presentation callbacks to settle before finalizing.
            try? await Task.sleep(for: .milliseconds(180))
            guard let self,
                  !Task.isCancelled,
                  self.isPencilLatencyFinalizing,
                  self.activePencilLatencyRecorder === recorder
            else { return }
            let report = recorder.finalize()
            if !self.isBenchmarkRunning {
                self.renderer?.onFramePresented = nil
            }
            self.activePencilLatencyRecorder = nil
            self.pencilLatencyFinalizeTask = nil
            self.isPencilLatencyFinalizing = false
            self.latestPencilLatencyReport = report
        }
    }

    public func cancelPencilLatencyRecording() {
        let hadPending = pendingPencilLatencyStart != nil
        pendingPencilLatencyStart = nil
        pencilLatencyFinalizeTask?.cancel()
        pencilLatencyFinalizeTask = nil
        guard hadPending || isPencilLatencyRecording || isPencilLatencyFinalizing || activePencilLatencyRecorder != nil else {
            return
        }
        isPencilLatencyRecording = false
        isPencilLatencyFinalizing = false
        activePencilLatencyRecorder = nil
        detachPencilLatencyRecorderFromCanvas()
        if !isBenchmarkRunning {
            renderer?.onFramePresented = nil
        }
    }

    private func applyInputLoopMode(_ resolved: CanvasInputLoopMode) {
        let changed = inputLoopMode != resolved
        if changed {
            rememberCanvasPosition()
            if let currentCanvas = canvasView, currentCanvas.isSwappedOnInputModeChange {
                tornDownSwappedCanvas = currentCanvas
                currentCanvas.tearDownInputLoops(retiringCanvas: true)
            }
            inputLoopMode = resolved
            inputLoopCanvasGeneration &+= 1
        }
        defaults.set(resolved.rawValue, forKey: Self.inputLoopModeDefaultsKey)
        if canvasView?.isSwappedOnInputModeChange != true {
            canvasView?.setInputLoopMode(resolved)
        }
    }

    private func beginPencilLatencyRecording(
        on targetCanvas: MetalInkCanvasUIView,
        requestedMode: CanvasInputLoopMode
    ) {
        let recorder = PencilLatencyRecorder(
            requestedInputMode: requestedMode,
            activeFrameLoopLabel: targetCanvas.activeFrameLoopLabel
        )
        activePencilLatencyRecorder = recorder
        pencilLatencyRecorderCanvasView = targetCanvas
        targetCanvas.attachPencilLatencyRecorder(recorder)
        isPencilLatencyRecording = true
    }

    private func detachPencilLatencyRecorderFromCanvas() {
        renderer?.onPencilGPUCompleted = nil
        let boundCanvas = pencilLatencyRecorderCanvasView
        pencilLatencyRecorderCanvasView = nil
        boundCanvas?.attachPencilLatencyRecorder(nil)
        if let currentCanvas = canvasView, currentCanvas !== boundCanvas {
            currentCanvas.attachPencilLatencyRecorder(nil)
        }
    }

    public func startBenchmark(iterations: Int = 5, usePDF: Bool? = nil, replayHandwriting: Bool = false) {
        guard !isBenchmarkRunning, let canvasView else { return }
        guard !canvasView.hasActiveTouch, !isWritingStripStrokeActive else {
            showWhisper("Finish the gesture before starting the benchmark")
            return
        }
        if hasPendingPencilLatencyStart || isPencilLatencyRecording || isPencilLatencyFinalizing {
            cancelPencilLatencyRecording()
        }
        saveWorkspacePreferences()
        agentShare?.stop()
        isBenchmarkRunning = true
        benchmarkProgressText = replayHandwriting ? "Preparing handwriting…" : "Preparing 200-stroke page…"
        benchmarkRunner.start(
            store: self,
            canvasView: canvasView,
            iterations: iterations,
            usePDF: usePDF ?? (activePage?.hasPDFBackground == true),
            replayHandwriting: replayHandwriting,
            onProgress: { [weak self] _, _, status in
                self?.benchmarkProgressText = status
            },
            onComplete: { [weak self] report in
                self?.isBenchmarkRunning = false
                self?.benchmarkProgressText = nil
                self?.latestBenchmarkReport = report
            }
        )
    }

    public func cancelBenchmark() {
        benchmarkRunner.cancel()
        isBenchmarkRunning = false
        benchmarkProgressText = nil
    }

    func triggerLaunchBenchmarkIfRequested() {
        guard !didTriggerLaunchBenchmark, InkBenchmarkRunner.isLaunchBenchmarkRequested else { return }
        didTriggerLaunchBenchmark = true
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(450))
            self?.startBenchmark(iterations: InkBenchmarkRunner.launchIterations,
                                 usePDF: ProcessInfo.processInfo.arguments.contains("--perf-bench-pdf"),
                                 replayHandwriting: InkBenchmarkRunner.launchReplayRequested)
        }
    }

    // MARK: - Vector PDF Export

    public func exportNotebookPDF(notebookId: String? = nil) -> URL? {
        let targetId = notebookId ?? activeNotebook?.id
        guard let targetId, let detail = bridge.getNotebookDetail(id: targetId) else { return nil }
        flushPendingPageSave(force: true)

        var exportPages: [ExportPageData] = []
        exportPages.reserveCapacity(detail.pages.count)
        for page in detail.pages {
            if let data = bridge.exportPageStrokes(pageId: page.id) {
                exportPages.append(data)
            }
        }

        do {
            let url = try VectorPDFExporter.exportNotebook(title: detail.title, pages: exportPages)
            exportedPDFURL = url
            return url
        } catch {
            Self.logger.error("PDF export failed: \(error.localizedDescription, privacy: .public)")
            return nil
        }
    }

    // MARK: - Library Backup Export & Restore

    public func exportLibraryBackup(pdfStore: PDFDocumentStore = .shared) -> URL? {
        backupError = nil
        do {
            return try LibraryBackupManager.exportBackup(
                databaseURL: bridge.databaseURL,
                pdfStore: pdfStore,
                coordinator: coordinator
            )
        } catch {
            backupError = error.localizedDescription
            Self.logger.error("Library backup export failed: \(error.localizedDescription, privacy: .public)")
            return nil
        }
    }

    @discardableResult
    public func restoreLibraryBackup(from url: URL, pdfStore: PDFDocumentStore = .shared) -> Bool {
        backupError = nil
        do {
            try LibraryBackupManager.restoreBackup(
                from: url,
                databaseURL: bridge.databaseURL,
                pdfStore: pdfStore,
                coordinator: coordinator
            )
            showWhisper("Backup restored")
            return true
        } catch {
            backupError = error.localizedDescription
            Self.logger.error("Library backup restore failed: \(error.localizedDescription, privacy: .public)")
            return false
        }
    }

    public func showWhisper(_ text: String) {
        whisperDismissTask?.cancel()
        transientWhisper = text
        whisperDismissTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(900))
            guard let self, !Task.isCancelled else { return }
            self.transientWhisper = nil
        }
    }
}
