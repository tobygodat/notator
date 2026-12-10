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

/// Root `@MainActor @Observable` state store bridging `NotatorBridge`, `MetalInkRenderer`,
/// the Claude-inspired Library sidebar/grid, and the edge-to-edge Metal editor canvas.
@MainActor
@Observable
public final class NotatorStore {
    private static let logger = Logger(subsystem: "com.tobygodat.notator", category: "NotatorStore")
    private static let preferredFitModeDefaultsKey = "notator.preferredFitMode"

    public let bridge: NotatorBridge
    let renderer: MetalInkRenderer?

    // Weak reference to live canvas view for dirty-rect invalidation & zoom reset
    private weak var canvasView: MetalInkCanvasUIView?

    // MARK: - Library State

    public var folders: [FolderItem] = []
    public var tags: [TagItem] = []
    public var notebooks: [NotebookItem] = []
    public var allNotebooksCount: Int = 0
    public var pinnedNotebooksCount: Int = 0
    public var recentNotebooksCount: Int = 0

    public var activeFilter: LibraryFilter = .allNotes
    public var searchQuery: String = ""
    public var layoutMode: LibraryLayoutMode = .grid

    // MARK: - Active Editor State

    public var activeNotebook: NotebookDetail? = nil
    public var activePageIndex: Int = 0
    public var toolSettings = ToolSettings()
    public var dockEdge: DockEdge = .bottom

    public var canUndo: Bool = false
    public var canRedo: Bool = false
    public var preferredFitMode: PreferredFitMode = .fitPage
    public var currentRelativeZoom: CGFloat = 1.0
    public var isZoomInteracting: Bool = false
    public var canvasRevision: Int = 0
    public var thumbnailRevision: Int = 0

    // Default quick-create preset + root-anchored New Note setup popover state
    public var defaultNewNotePreset: NewNotePreset = NewNotePreset()
    public var isNewNoteSetupPresented: Bool = false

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

    // MARK: - Chrome Visibility & Popovers

    public var columnVisibility: NavigationSplitViewVisibility = .detailOnly
    public var activePopover: ActiveCanvasPopover = .none
    public var focusMode: Bool = false
    public var isChromeAutoFaded: Bool = false
    public var whisperToastText: String? = nil

    // Pencil Pro Squeeze radial/mini-palette
    public var isSqueezePaletteVisible: Bool = false
    public var squeezePaletteAnchor: CGPoint = .zero

    // Exported PDF share URL
    public var exportedPDFURL: URL? = nil

    // Built-in 120Hz Benchmark Harness state
    public var isBenchmarkRunning: Bool = false
    public var benchmarkProgressText: String? = nil
    public var latestBenchmarkReport: InkBenchmarkReport? = nil

    private var whisperDismissTask: Task<Void, Never>?
    private var pendingSaveTask: Task<Void, Never>?
    private var hasPendingPageSave: Bool = false
    private var openedBridgePageId: String? = nil
    @ObservationIgnored private var hasUnpublishedThumbnailInvalidation: Bool = false
    private let benchmarkRunner = InkBenchmarkRunner()
    private var didTriggerLaunchBenchmark: Bool = false

    public var activePage: PageSummary? {
        guard let nb = activeNotebook, nb.pages.indices.contains(activePageIndex) else {
            return nil
        }
        return nb.pages[activePageIndex]
    }

    public init(bridge: NotatorBridge = NotatorBridge()) {
        self.bridge = bridge
        self.renderer = MetalInkRenderer()
        if let rawMode = UserDefaults.standard.string(forKey: Self.preferredFitModeDefaultsKey),
           let savedMode = PreferredFitMode(rawValue: rawMode) {
            self.preferredFitMode = savedMode
        }
        reloadLibrary()

        // Open the most recent notebook on cold launch, or create a clean first note
        if let first = notebooks.first {
            openNotebook(id: first.id)
        } else {
            createNotebook(title: "Untitled Note", surface: .warmAlabaster, template: .dotted)
        }
    }

    func attachCanvasView(_ view: MetalInkCanvasUIView) {
        self.canvasView = view
    }

    // MARK: - Library Operations

    public func reloadLibrary() {
        folders = bridge.listFolders()
        tags = bridge.listTags()

        let all = bridge.listNotebooks()
        allNotebooksCount = all.count
        pinnedNotebooksCount = all.filter(\.isPinned).count
        let weekAgo = Int64(Date().addingTimeInterval(-7 * 86_400).timeIntervalSince1970)
        recentNotebooksCount = all.filter { $0.updatedAt >= weekAgo }.count

        applyCurrentFilter()
    }

    public func applyCurrentFilter() {
        let query = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        let searchArg = query.isEmpty ? nil : query

        switch activeFilter {
        case .allNotes:
            notebooks = bridge.listNotebooks(searchQuery: searchArg)
        case .pinned:
            notebooks = bridge.listNotebooks(pinnedOnly: true, searchQuery: searchArg)
        case .recent:
            let weekAgo = Int64(Date().addingTimeInterval(-7 * 86_400).timeIntervalSince1970)
            notebooks = bridge.listNotebooks(searchQuery: searchArg).filter { $0.updatedAt >= weekAgo }
        case .folder(let folderId):
            notebooks = bridge.listNotebooks(folderId: folderId, searchQuery: searchArg)
        case .tag(let tagId):
            notebooks = bridge.listNotebooks(tagId: tagId, searchQuery: searchArg)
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
        return newId
    }

    @discardableResult
    public func createNotebook(
        preset: NewNotePreset,
        title: String = "Untitled Note",
        folderId: String? = nil
    ) -> String? {
        createNotebook(
            title: title,
            folderId: folderId,
            surface: preset.surface,
            template: preset.template,
            widthPt: preset.widthPoints,
            heightPt: preset.heightPoints
        )
    }

    public func openNotebook(id: String) {
        flushPendingPageSave(force: true)
        guard let detail = bridge.getNotebookDetail(id: id) else { return }
        activeNotebook = detail
        activePageIndex = 0
        activePopover = .none
        isSqueezePaletteVisible = false
        lassoSelectedCount = 0
        lassoSelectionScreenRect = nil

        if let firstPage = detail.pages.first {
            _ = bridge.openPage(id: firstPage.id)
            openedBridgePageId = firstPage.id
            syncBrush()
            refreshUndoRedoState(markThumbnailDirty: false)
            canvasRevision &+= 1
        }
    }

    public func closeActiveNotebookToLibrary() {
        flushPendingPageSave(force: true)
        markThumbnailsDirty(pageId: activePage?.id)
        activeNotebook = nil
        openedBridgePageId = nil
        activePopover = .none
        isSqueezePaletteVisible = false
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
        }
    }

    public func togglePinNotebook(id: String, currentlyPinned: Bool) {
        if bridge.setNotebookPinned(id: id, pinned: !currentlyPinned) {
            if activeNotebook?.id == id {
                activeNotebook?.isPinned = !currentlyPinned
            }
            reloadLibrary()
        }
    }

    public func moveNotebook(id: String, toFolderId folderId: String?) {
        if bridge.moveNotebook(id: id, folderId: folderId) {
            if activeNotebook?.id == id {
                activeNotebook?.folderId = folderId
            }
            reloadLibrary()
        }
    }

    public func duplicateNotebook(id: String) {
        if bridge.duplicateNotebook(id: id) != nil {
            reloadLibrary()
        }
    }

    public func deleteNotebook(id: String) {
        if bridge.deleteNotebook(id: id) {
            if activeNotebook?.id == id {
                activeNotebook = nil
            }
            reloadLibrary()
        }
    }

    public func createFolder(name: String) {
        let cleaned = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return }
        if bridge.createFolder(name: cleaned) != nil {
            reloadLibrary()
        }
    }

    public func deleteFolder(id: String) {
        if bridge.deleteFolder(id: id) {
            if case .folder(let activeId) = activeFilter, activeId == id {
                activeFilter = .allNotes
            }
            reloadLibrary()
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
    }

    public func toggleTag(_ tag: TagItem, onNotebook notebook: NotebookItem) {
        let hasTag = notebook.tags.contains(where: { $0.id == tag.id })
        if hasTag {
            _ = bridge.removeTag(notebookId: notebook.id, tagId: tag.id)
        } else {
            _ = bridge.addTag(notebookId: notebook.id, tagId: tag.id)
        }
        reloadLibrary()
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

    /// Ensures the Rust engine has `activePage` opened (called on scroll settle, stroke start, or edits).
    public func commitActivePageOpenIfNeeded() {
        guard let page = activePage, openedBridgePageId != page.id else { return }
        flushPendingPageSave(force: false)
        _ = bridge.openPage(id: page.id)
        openedBridgePageId = page.id
        syncBrush()
        refreshUndoRedoState(markThumbnailDirty: false)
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
            flushPendingPageSave(force: false)
            _ = bridge.openPage(id: page.id)
            openedBridgePageId = page.id
            syncBrush()
            refreshUndoRedoState(markThumbnailDirty: false)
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
            flushPendingPageSave(force: true)
            activePageIndex = index
            _ = bridge.openPage(id: page.id)
            openedBridgePageId = page.id
            syncBrush()
            refreshUndoRedoState(markThumbnailDirty: false)
            lassoSelectedCount = 0
            lassoSelectionScreenRect = nil
        }
        canvasView?.scrollToPage(at: index, animated: true)
    }

    public func addPageFromPullGesture() {
        guard let nb = activeNotebook else { return }
        let lastPage = nb.pages.last
        let resolvedSurface: NotatorTokens.PaperSurface
        let resolvedTemplate: NotatorTokens.PaperTemplate
        if let lastPage, !lastPage.hasPDFBackground {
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

        flushPendingPageSave(force: true)
        pullToAddProgress = 0
        isPullToAddArmed = false

        if let refreshed = bridge.getNotebookDetail(id: nb.id) {
            activeNotebook = refreshed
            let nextIndex = max(0, refreshed.pages.count - 1)
            activePageIndex = nextIndex
            if refreshed.pages.indices.contains(nextIndex) {
                let pageId = refreshed.pages[nextIndex].id
                _ = bridge.openPage(id: pageId)
                openedBridgePageId = pageId
                syncBrush()
                refreshUndoRedoState(markThumbnailDirty: false)
                lassoSelectedCount = 0
                lassoSelectionScreenRect = nil
                canvasView?.scrollToPage(at: nextIndex, animated: true)
                showWhisper("Page \(nextIndex + 1)")
            }
        }
        reloadLibrary()
    }

    public func addPageToActiveNotebook(
        surface: NotatorTokens.PaperSurface? = nil,
        template: NotatorTokens.PaperTemplate? = nil,
        widthPt: Float? = nil,
        heightPt: Float? = nil
    ) {
        guard let nb = activeNotebook else { return }
        let fallbackPage = activePage ?? nb.pages.last
        let defaultSurface: NotatorTokens.PaperSurface = if let fallbackPage, !fallbackPage.hasPDFBackground {
            fallbackPage.paperSurface
        } else {
            .warmAlabaster
        }
        let defaultTemplate: NotatorTokens.PaperTemplate = if let fallbackPage, !fallbackPage.hasPDFBackground {
            fallbackPage.template
        } else {
            .dotted
        }
        let resolvedSurface = surface ?? defaultSurface
        let resolvedTemplate = template ?? defaultTemplate
        let resolvedWidth = widthPt ?? fallbackPage?.widthPoints ?? 612
        let resolvedHeight = heightPt ?? fallbackPage?.heightPoints ?? 792
        guard bridge.addPage(
            notebookId: nb.id,
            surface: resolvedSurface,
            template: resolvedTemplate,
            widthPt: resolvedWidth,
            heightPt: resolvedHeight
        ) != nil else { return }
        flushPendingPageSave(force: true)
        if let refreshed = bridge.getNotebookDetail(id: nb.id) {
            activeNotebook = refreshed
            let nextIndex = max(0, refreshed.pages.count - 1)
            activePageIndex = nextIndex
            if refreshed.pages.indices.contains(nextIndex) {
                let pageId = refreshed.pages[nextIndex].id
                _ = bridge.openPage(id: pageId)
                openedBridgePageId = pageId
                syncBrush()
                refreshUndoRedoState(markThumbnailDirty: false)
                lassoSelectedCount = 0
                lassoSelectionScreenRect = nil
                canvasView?.scrollToPage(at: nextIndex, animated: true)
            }
        }
        reloadLibrary()
    }

    public func updateActivePageAppearance(
        surface: NotatorTokens.PaperSurface? = nil,
        template: NotatorTokens.PaperTemplate? = nil
    ) {
        guard var nb = activeNotebook, nb.pages.indices.contains(activePageIndex) else { return }
        let current = nb.pages[activePageIndex]
        let newSurface = surface ?? current.paperSurface
        let newTemplate = template ?? current.template
        guard bridge.setPageAppearance(id: current.id, surface: newSurface, template: newTemplate) else { return }

        nb.pages[activePageIndex].paperSurface = newSurface
        nb.pages[activePageIndex].template = newTemplate
        activeNotebook = nb
        syncBrush()
        canvasView?.invalidateAllTiles(pageId: current.id)
        markThumbnailsDirty(pageId: current.id)
        reloadLibrary()
    }

    public func clearActivePage() {
        commitActivePageOpenIfNeeded()
        let dirty = bridge.clearPage()
        flushPendingPageSave(force: true)
        canvasView?.invalidateDirtyRect(dirty, pageId: activePage?.id)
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
                PDFDocumentStore.shared.deleteAsset(assetId: info.assetId)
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
                PDFDocumentStore.shared.deleteAsset(assetId: info.assetId)
                pdfImportError = bridge.lastError() ?? "Could not create notebook for PDF."
                showWhisper("PDF import failed")
                return
            }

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
                PDFDocumentStore.shared.deleteAsset(assetId: info.assetId)
                pdfImportError = PDFDocumentStoreError.emptyDocument(url).localizedDescription
                showWhisper("PDF import failed")
                return
            }

            let firstAppendedIndex = nb.pages.count
            flushPendingPageSave(force: true)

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
                if refreshed.pages.indices.contains(targetIndex) {
                    let pageId = refreshed.pages[targetIndex].id
                    _ = bridge.openPage(id: pageId)
                    openedBridgePageId = pageId
                    syncBrush()
                    refreshUndoRedoState(markThumbnailDirty: false)
                    lassoSelectedCount = 0
                    lassoSelectionScreenRect = nil
                    canvasView?.scrollToPage(at: targetIndex, animated: true)
                }
            }
            reloadLibrary()
            let count = info.pageSizes.count
            showWhisper(count == 1 ? "Added 1 PDF page" : "Added \(count) PDF pages")
        } catch {
            pdfImportError = error.localizedDescription
            Self.logger.error("PDF append failed: \(error.localizedDescription, privacy: .public)")
            showWhisper("PDF import failed")
        }
    }

    // MARK: - Tool Selection, Undo / Redo & Gestures

    public func selectTool(_ tool: ToolKind) {
        if toolSettings.activeTool == tool {
            // Tap already-active tool -> toggle compact anchored popover (zero extra chrome rows)
            if case .toolSettings(let openTool) = activePopover, openTool == tool {
                activePopover = .none
            } else if tool != .lasso {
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

    public func selectQuickColorSlot(_ slot: Int) {
        guard (0..<3).contains(slot) else { return }
        let isAlreadySelected = toolSettings.selectedQuickColorSlot == slot
        if isAlreadySelected && toolSettings.activeTool != .eraser && toolSettings.activeTool != .lasso {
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
        guard (0..<3).contains(slot) else { return }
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

    public func applyPenPreset(at index: Int) {
        guard toolSettings.penPresets.indices.contains(index) else { return }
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
        let surface: NotatorTokens.PaperSurface = if let page = activePage {
            page.hasPDFBackground ? .purePaper : page.paperSurface
        } else {
            .warmAlabaster
        }
        bridge.setBrush(toolSettings.toCBrushConfig(for: surface))
    }

    public func performUndo(showWhisperIfHidden: Bool = false) {
        commitActivePageOpenIfNeeded()
        guard bridge.canUndo() else { return }
        let dirty = bridge.undo()
        scheduleDebouncedPageSave()
        if lassoSelectedCount != 0 || lassoSelectionScreenRect != nil {
            lassoSelectedCount = 0
            lassoSelectionScreenRect = nil
            canvasView?.refreshLassoBoundsOverlay()
        }
        canvasView?.invalidateDirtyRect(dirty, pageId: activePage?.id)
        refreshUndoRedoState()
        if showWhisperIfHidden && (focusMode || isChromeAutoFaded) {
            showWhisper("Undo")
        }
    }

    public func performRedo(showWhisperIfHidden: Bool = false) {
        commitActivePageOpenIfNeeded()
        guard bridge.canRedo() else { return }
        let dirty = bridge.redo()
        scheduleDebouncedPageSave()
        if lassoSelectedCount != 0 || lassoSelectionScreenRect != nil {
            lassoSelectedCount = 0
            lassoSelectionScreenRect = nil
            canvasView?.refreshLassoBoundsOverlay()
        }
        canvasView?.invalidateDirtyRect(dirty, pageId: activePage?.id)
        refreshUndoRedoState()
        if showWhisperIfHidden && (focusMode || isChromeAutoFaded) {
            showWhisper("Redo")
        }
    }

    public func deleteLassoSelection() {
        let dirty = bridge.lassoDeleteSelected()
        scheduleDebouncedPageSave()
        lassoSelectedCount = 0
        lassoSelectionScreenRect = nil
        canvasView?.invalidateDirtyRect(dirty, pageId: activePage?.id)
        canvasView?.refreshLassoBoundsOverlay()
        refreshUndoRedoState()
    }

    public func recolorLassoSelection(swatchIndex: Int) {
        guard NotatorTokens.inkSwatches.indices.contains(swatchIndex) else { return }
        let surface = activePage?.paperSurface ?? .warmAlabaster
        let rgba = NotatorTokens.inkSwatches[swatchIndex].rgbaFloat(for: surface, alpha: -1.0)
        // Pass a = -1.0 so Rust lasso_recolor preserves each stroke's existing alpha (e.g. highlighter translucency).
        let dirty = bridge.lassoRecolor(r: rgba.x, g: rgba.y, b: rgba.z, a: -1.0)
        scheduleDebouncedPageSave()
        canvasView?.invalidateDirtyRect(dirty, pageId: activePage?.id)
        refreshUndoRedoState()
    }

    public func copyLassoSelection() {
        let count = bridge.lassoCopy()
        lassoHasClipboard = bridge.lassoHasClipboard()
        guard count > 0 else { return }
        showWhisper(count == 1 ? "Copied 1 stroke" : "Copied \(count) strokes")
    }

    public func duplicateLassoSelection() {
        let dirty = bridge.lassoDuplicate(offsetX: 22, offsetY: 22)
        scheduleDebouncedPageSave()
        lassoSelectedCount = bridge.lassoSelectedCount()
        canvasView?.invalidateDirtyRect(dirty, pageId: activePage?.id)
        canvasView?.refreshLassoBoundsOverlay()
        refreshUndoRedoState()
    }

    public func pasteLassoAtViewportCenter() {
        commitActivePageOpenIfNeeded()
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
        refreshUndoRedoState()
    }

    // MARK: - Debounced Main-Actor SQLite Persistence (Zero Between-Word Stalls)

    /// Debounces SQLite WAL flash I/O by 350ms after pen lift; cancelled immediately when the next stroke starts.
    public func scheduleDebouncedPageSave() {
        hasPendingPageSave = true
        pendingSaveTask?.cancel()
        pendingSaveTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(350))
            guard let self, !Task.isCancelled, self.hasPendingPageSave else { return }
            self.hasPendingPageSave = false
            _ = self.bridge.saveActivePage()
            if self.hasUnpublishedThumbnailInvalidation {
                self.hasUnpublishedThumbnailInvalidation = false
                self.thumbnailRevision &+= 1
            }
        }
    }

    public func cancelPendingPageSave() {
        pendingSaveTask?.cancel()
        pendingSaveTask = nil
    }

    public func flushPendingPageSave(force: Bool = false) {
        pendingSaveTask?.cancel()
        pendingSaveTask = nil
        if force || hasPendingPageSave {
            hasPendingPageSave = false
            _ = bridge.saveActivePage()
        }
        if hasUnpublishedThumbnailInvalidation {
            hasUnpublishedThumbnailInvalidation = false
            thumbnailRevision &+= 1
        }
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
        if isChromeAutoFaded {
            isChromeAutoFaded = false
        } else if focusMode {
            focusMode = false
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

    public func setPreferredFitMode(_ mode: PreferredFitMode) {
        if preferredFitMode != mode {
            preferredFitMode = mode
        }
        UserDefaults.standard.set(mode.rawValue, forKey: Self.preferredFitModeDefaultsKey)
    }

    public func resetZoom(animated: Bool = true) {
        setPreferredFitMode(.fitPage)
        canvasView?.resetZoomToFit(animated: animated)
    }

    public func fitPageWidth(animated: Bool = true) {
        setPreferredFitMode(.fitWidth)
        canvasView?.fitToWidth(animated: animated)
    }

    // MARK: - 120Hz On-Device Ink Benchmark Harness

    public func startBenchmark(iterations: Int = 5) {
        guard !isBenchmarkRunning, let canvasView else { return }
        isBenchmarkRunning = true
        benchmarkProgressText = "Preparing 200-stroke page…"
        benchmarkRunner.start(
            store: self,
            canvasView: canvasView,
            iterations: iterations,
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
            self?.startBenchmark(iterations: InkBenchmarkRunner.launchIterations)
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

    public func showWhisper(_ text: String) {
        whisperDismissTask?.cancel()
        whisperToastText = text
        whisperDismissTask = Task {
            try? await Task.sleep(for: .milliseconds(900))
            if !Task.isCancelled {
                self.whisperToastText = nil
            }
        }
    }
}
