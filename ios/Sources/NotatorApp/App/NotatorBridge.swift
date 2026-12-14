import CNotatorCore
import CoreGraphics
import Foundation
import os

extension NotatorInkVertex {
    // The first three vertices of a Pencil quad define the transform from
    // nib space to paper. CPU previews must exclude transparent padding.
    func appendGraphiteSweep(_ b: Self, _ c: Self, to path: CGMutablePath,
                             scaleX: CGFloat = 1, scaleY: CGFloat = 1) {
        let transform = CGAffineTransform(
            a: CGFloat((c.x - b.x) / (c.u - b.u)) * scaleX,
            b: CGFloat((c.y - b.y) / (c.u - b.u)) * scaleY,
            c: CGFloat((x - b.x) / (v - b.v)) * scaleX,
            d: CGFloat((y - b.y) / (v - b.v)) * scaleY,
            tx: CGFloat((x + c.x) * 0.5) * scaleX,
            ty: CGFloat((y + c.y) * 0.5) * scaleY
        )
        let radius: CGFloat = 1 / 1.28
        let extent = CGFloat(edge_dist - 1) + radius
        path.addRoundedRect(in: CGRect(x: -extent, y: -radius, width: 2 * extent, height: 2 * radius),
                            cornerWidth: radius, cornerHeight: radius, transform: transform)
    }
}

extension EraserMode {
    var coreTool: NotatorToolKind {
        switch self {
        case .stroke: NOTATOR_TOOL_ERASER_STROKE
        case .standard, .precision: NOTATOR_TOOL_ERASER_PRECISION
        case .layer: NOTATOR_TOOL_ERASER_LAYER
        }
    }
}

/// Owns the C `NotatorEngine*` pointer lifetime cleanly without needing isolated `deinit`.
private final class EngineHandle {
    let raw: OpaquePointer

    init(_ raw: OpaquePointer) {
        self.raw = raw
    }

    deinit {
        notator_engine_free(raw)
    }
}

/// Clean `@MainActor` Swift 6 FFI bridge over `CNotatorCore` (`notator_core.h`).
/// Owns the `NotatorEngine*` handle lifetime, SQLite path at `Application Support/notator.sqlite`,
/// JSON decoding, and zero-copy vertex buffer accessors.
@MainActor
public final class NotatorBridge {
    private static let logger = Logger(subsystem: "com.tobygodat.notator", category: "NotatorBridge")

    private var handle: EngineHandle?
    private var engine: OpaquePointer? { handle?.raw }
    private let decoder = JSONDecoder()
    let databaseURL: URL
    let usesDefaultDatabase: Bool

    public init(databaseURL: URL? = nil) {
        self.usesDefaultDatabase = (databaseURL == nil)
        let url = databaseURL ?? Self.defaultDatabaseURL()
        self.databaseURL = url
        LibraryBackupManager.recoverInterruptedRestoreIfNeeded(databaseURL: url)
        _ = openEngine()
    }

    public var isReady: Bool { engine != nil }

    /// Releases the underlying Rust engine and flushes/closes SQLite connections deterministically.
    public func close() {
        handle = nil
    }

    /// Reopens the SQLite database at `databaseURL` after a coordinated close (for example backup restore).
    @discardableResult
    public func reopen() -> Bool {
        handle = nil
        return openEngine()
    }

    @discardableResult
    private func openEngine() -> Bool {
        do {
            try FileManager.default.createDirectory(
                at: databaseURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
        } catch {
            Self.logger.error("Failed creating Application Support directory: \(error.localizedDescription, privacy: .public)")
        }

        let rawPtr = databaseURL.path.withCString { cPath in
            notator_engine_new(cPath)
        }
        self.handle = rawPtr.map(EngineHandle.init)
        if self.handle == nil {
            Self.logger.fault("notator_engine_new returned NULL for path: \(self.databaseURL.path, privacy: .public)")
            return false
        }
        return true
    }

    public func lastError() -> String? {
        guard let engine else { return "Engine not initialized" }
        return takeString(notator_last_error(engine))
    }

    // MARK: - Folders

    public func createFolder(name: String) -> String? {
        guard let engine,
              let json = name.withCString({ takeString(notator_folder_create(engine, $0)) })
        else { return nil }
        return decode(FolderItem.self, from: json)?.id
    }

    @discardableResult
    public func renameFolder(id: String, newName: String) -> Bool {
        guard let engine else { return false }
        return id.withCString { cid in
            newName.withCString { cname in
                notator_folder_rename(engine, cid, cname)
            }
        }
    }

    @discardableResult
    public func deleteFolder(id: String) -> Bool {
        guard let engine else { return false }
        return id.withCString { notator_folder_delete(engine, $0) }
    }

    public func listFolders() -> [FolderItem] {
        guard let engine, let json = takeString(notator_folders_list_json(engine)) else { return [] }
        return decode([FolderItem].self, from: json) ?? []
    }

    // MARK: - Tags

    public func createTag(name: String) -> String? {
        guard let engine,
              let json = name.withCString({ takeString(notator_tag_create(engine, $0)) })
        else { return nil }
        return decode(TagItem.self, from: json)?.id
    }

    @discardableResult
    public func deleteTag(id: String) -> Bool {
        guard let engine else { return false }
        return id.withCString { notator_tag_delete(engine, $0) }
    }

    public func listTags() -> [TagItem] {
        guard let engine, let json = takeString(notator_tags_list_json(engine)) else { return [] }
        return decode([TagItem].self, from: json) ?? []
    }

    @discardableResult
    public func addTag(notebookId: String, tagId: String) -> Bool {
        guard let engine else { return false }
        return notebookId.withCString { cn in
            tagId.withCString { ct in
                notator_notebook_add_tag(engine, cn, ct)
            }
        }
    }

    @discardableResult
    public func removeTag(notebookId: String, tagId: String) -> Bool {
        guard let engine else { return false }
        return notebookId.withCString { cn in
            tagId.withCString { ct in
                notator_notebook_remove_tag(engine, cn, ct)
            }
        }
    }

    // MARK: - Notebooks

    public func createNotebook(
        title: String,
        folderId: String?,
        surface: NotatorTokens.PaperSurface,
        template: NotatorTokens.PaperTemplate,
        widthPt: Float = 612,
        heightPt: Float = 792
    ) -> String? {
        createNotebookWithSize(
            title: title,
            folderId: folderId,
            surface: surface,
            template: template,
            widthPt: widthPt,
            heightPt: heightPt
        )
    }

    public func createNotebookWithSize(
        title: String,
        folderId: String?,
        surface: NotatorTokens.PaperSurface,
        template: NotatorTokens.PaperTemplate,
        widthPt: Float,
        heightPt: Float
    ) -> String? {
        guard let engine else { return nil }
        let cSurface = NotatorPaperSurface(rawValue: UInt32(surface.rawValue))
        let cTemplate = NotatorPaperTemplate(rawValue: UInt32(template.rawValue))
        guard let json = title.withCString({ cTitle in
            withOptionalCString(folderId) { cFolder in
                takeString(
                    notator_notebook_create_with_size(
                        engine,
                        cTitle,
                        cFolder,
                        cSurface,
                        cTemplate,
                        widthPt,
                        heightPt
                    )
                )
            }
        }) else { return nil }
        return decode(NotebookItem.self, from: json)?.id
    }

    public func listNotebooks(
        folderId: String? = nil,
        tagId: String? = nil,
        pinnedOnly: Bool = false,
        searchQuery: String? = nil
    ) -> [NotebookItem] {
        guard let engine else { return [] }
        let trimmedQuery = searchQuery?.trimmingCharacters(in: .whitespacesAndNewlines)
        let queryArg = (trimmedQuery?.isEmpty == false) ? trimmedQuery : nil
        let json = withOptionalCString(folderId) { cFolder in
            withOptionalCString(tagId) { cTag in
                withOptionalCString(queryArg) { cSearch in
                    takeString(notator_notebook_list_json(engine, cFolder, cTag, pinnedOnly, cSearch))
                }
            }
        }
        guard let json else { return [] }
        return decode([NotebookItem].self, from: json) ?? []
    }

    public func getNotebookDetail(id: String) -> NotebookDetail? {
        guard let engine,
              let json = id.withCString({ takeString(notator_notebook_get_json(engine, $0)) })
        else { return nil }
        return decode(NotebookDetail.self, from: json)
    }

    @discardableResult
    public func renameNotebook(id: String, newTitle: String) -> Bool {
        guard let engine else { return false }
        return id.withCString { cid in
            newTitle.withCString { ct in
                notator_notebook_rename(engine, cid, ct)
            }
        }
    }

    @discardableResult
    public func setNotebookPinned(id: String, pinned: Bool) -> Bool {
        guard let engine else { return false }
        return id.withCString { notator_notebook_set_pinned(engine, $0, pinned) }
    }

    @discardableResult
    public func moveNotebook(id: String, folderId: String?) -> Bool {
        guard let engine else { return false }
        return id.withCString { cid in
            withOptionalCString(folderId) { cFolder in
                notator_notebook_move_folder(engine, cid, cFolder)
            }
        }
    }

    public func duplicateNotebook(id: String) -> String? {
        guard let engine,
              let json = id.withCString({ takeString(notator_notebook_duplicate(engine, $0)) })
        else { return nil }
        return decode(NotebookItem.self, from: json)?.id
    }

    @discardableResult
    public func deleteNotebook(id: String) -> Bool {
        guard let engine else { return false }
        return id.withCString { notator_notebook_delete(engine, $0) }
    }

    // MARK: - Pages

    public func addPage(
        notebookId: String,
        surface: NotatorTokens.PaperSurface,
        template: NotatorTokens.PaperTemplate,
        widthPt: Float = 612,
        heightPt: Float = 792
    ) -> String? {
        guard let engine else { return nil }
        let cSurface = NotatorPaperSurface(rawValue: UInt32(surface.rawValue))
        let cTemplate = NotatorPaperTemplate(rawValue: UInt32(template.rawValue))
        guard let json = notebookId.withCString({ cid in
            takeString(notator_page_add(engine, cid, cSurface, cTemplate, widthPt, heightPt))
        }) else { return nil }
        return decode(PageSummary.self, from: json)?.id
    }

    public func addPageWithPDF(
        notebookId: String,
        surface: NotatorTokens.PaperSurface,
        template: NotatorTokens.PaperTemplate,
        widthPt: Float,
        heightPt: Float,
        pdfAssetId: String?,
        pdfPageIndex: Int32
    ) -> String? {
        guard let engine else { return nil }
        let cSurface = NotatorPaperSurface(rawValue: UInt32(surface.rawValue))
        let cTemplate = NotatorPaperTemplate(rawValue: UInt32(template.rawValue))
        guard let json = notebookId.withCString({ cid in
            withOptionalCString(pdfAssetId) { cPdfId in
                takeString(
                    notator_page_add_with_pdf(
                        engine,
                        cid,
                        cSurface,
                        cTemplate,
                        widthPt,
                        heightPt,
                        cPdfId,
                        pdfPageIndex
                    )
                )
            }
        }) else { return nil }
        return decode(PageSummary.self, from: json)?.id
    }

    @discardableResult
    public func setPagePDFBackground(
        pageId: String,
        pdfAssetId: String?,
        pdfPageIndex: Int32
    ) -> Bool {
        guard let engine else { return false }
        return pageId.withCString { cid in
            withOptionalCString(pdfAssetId) { cPdfId in
                notator_page_set_pdf_background(engine, cid, cPdfId, pdfPageIndex)
            }
        }
    }

    @discardableResult
    public func deletePage(id: String) -> Bool {
        guard let engine else { return false }
        return id.withCString { notator_page_delete(engine, $0) }
    }

    @discardableResult
    func extendRightMargin(pageId: String, to points: Float) -> Bool {
        guard let engine else { return false }
        return pageId.withCString { notator_page_extend_right_margin(engine, $0, points) }
    }

    func setNotebookAppearance(
        id: String,
        surface: NotatorTokens.PaperSurface?,
        template: NotatorTokens.PaperTemplate?
    ) -> Bool {
        guard let engine else { return false }
        var color = NotatorPaperSurface(rawValue: UInt32(surface?.rawValue ?? 0))
        var pattern = NotatorPaperTemplate(rawValue: UInt32(template?.rawValue ?? 0))
        return id.withCString { notebook in
            withUnsafePointer(to: &color) { colorPtr in
                withUnsafePointer(to: &pattern) { patternPtr in
                    notator_notebook_set_appearance(
                        engine, notebook, surface == nil ? nil : colorPtr, template == nil ? nil : patternPtr
                    )
                }
            }
        }
    }

    @discardableResult
    public func setPageAppearance(
        id: String,
        surface: NotatorTokens.PaperSurface,
        template: NotatorTokens.PaperTemplate
    ) -> Bool {
        guard let engine else { return false }
        let cSurface = NotatorPaperSurface(rawValue: UInt32(surface.rawValue))
        let cTemplate = NotatorPaperTemplate(rawValue: UInt32(template.rawValue))
        return id.withCString { notator_page_set_appearance(engine, $0, cSurface, cTemplate) }
    }

    @discardableResult
    public func openPage(id: String) -> Bool {
        guard let engine else { return false }
        return id.withCString { notator_page_open(engine, $0) }
    }

    @discardableResult
    public func saveActivePage() -> Bool {
        guard let engine else { return false }
        return notator_page_save(engine)
    }

    @discardableResult
    public func enqueueActivePageSave() -> Bool {
        guard let engine else { return false }
        return notator_page_save_async(engine)
    }

    @discardableResult
    public func flushSaves() -> Bool {
        guard let engine else { return false }
        return notator_saves_flush(engine)
    }

    public func hasPendingSaves() -> Bool {
        guard let engine else { return false }
        return notator_saves_has_pending(engine)
    }

    public func lastSaveError() -> String? {
        guard let engine else { return "Engine not initialized" }
        return takeString(notator_saves_last_error(engine))
    }

    @discardableResult
    public func checkpointStorage() -> Bool {
        guard let engine else { return false }
        return notator_storage_checkpoint(engine)
    }

    public func referencedPDFAssetIDs() -> Set<String>? {
        guard let engine,
              let json = takeString(notator_pdf_referenced_assets_json(engine)),
              let list = decode([String].self, from: json)
        else { return nil }
        return Set(list)
    }

    @discardableResult
    public func reloadCachedPage(id: String) -> Bool {
        guard let engine else { return false }
        return id.withCString { notator_page_reload(engine, $0) }
    }

    // MARK: - CloudKit Sync Bridge

    @discardableResult
    public func setNotebookAutoBlank(id: String, isAutoBlank: Bool) -> Bool {
        guard let engine else { return false }
        return id.withCString { notator_notebook_set_auto_blank(engine, $0, isAutoBlank) }
    }

    @discardableResult
    public func upsertPDFAsset(
        assetId: String,
        sha256: String,
        byteSize: Int64,
        pageCount: Int32,
        localState: Int32
    ) -> Bool {
        guard let engine else { return false }
        return assetId.withCString { cid in
            sha256.withCString { chash in
                notator_pdf_asset_upsert(engine, cid, chash, byteSize, pageCount, localState)
            }
        }
    }

    @discardableResult
    public func setPDFAssetLocalState(assetId: String, localState: Int32) -> Bool {
        guard let engine else { return false }
        return assetId.withCString { notator_pdf_asset_set_local_state(engine, $0, localState) }
    }

    public func listPDFAssets() -> [SyncedPDFAssetRecord] {
        guard let engine, let json = takeString(notator_pdf_assets_list_json(engine)) else { return [] }
        return decode([SyncedPDFAssetRecord].self, from: json) ?? []
    }

    @discardableResult
    public func upsertScratchSheet(
        notebookId: String,
        widthPt: Float,
        heightPt: Float,
        strokesBlob: Data
    ) -> Bool {
        guard let engine else { return false }
        return notebookId.withCString { cid in
            strokesBlob.withUnsafeBytes { raw in
                let ptr = raw.baseAddress?.assumingMemoryBound(to: UInt8.self)
                return notator_scratch_sheet_upsert(engine, cid, widthPt, heightPt, ptr, strokesBlob.count)
            }
        }
    }

    public func readScratchSheetBlob(notebookId: String) -> Data? {
        guard let engine else { return nil }
        let buf = notebookId.withCString { notator_scratch_sheet_read_blob(engine, $0) }
        return takeByteBuf(buf)
    }

    @discardableResult
    public func syncSetState(key: String, data: Data) -> Bool {
        guard let engine else { return false }
        return key.withCString { ckey in
            data.withUnsafeBytes { raw in
                let ptr = raw.baseAddress?.assumingMemoryBound(to: UInt8.self)
                return notator_sync_set_state(engine, ckey, ptr, data.count)
            }
        }
    }

    public func syncGetState(key: String) -> Data? {
        guard let engine else { return nil }
        let buf = key.withCString { notator_sync_get_state(engine, $0) }
        return takeByteBuf(buf)
    }

    public func syncPendingChanges(limit: UInt32 = 200) -> [PendingSyncChangeDTO] {
        guard let engine, let json = takeString(notator_sync_pending_changes_json(engine, limit)) else {
            return []
        }
        return decode([PendingSyncChangeDTO].self, from: json) ?? []
    }

    public func syncReadRecordBlob(recordType: String, recordId: String) -> Data? {
        guard let engine else { return nil }
        let buf = recordType.withCString { ct in
            recordId.withCString { cid in
                notator_sync_read_record_blob(engine, ct, cid)
            }
        }
        return takeByteBuf(buf)
    }

    public func syncReadSystemFields(recordType: String, recordId: String) -> Data? {
        guard let engine else { return nil }
        let buf = recordType.withCString { ct in
            recordId.withCString { cid in
                notator_sync_read_system_fields(engine, ct, cid)
            }
        }
        return takeByteBuf(buf)
    }

    @discardableResult
    public func syncMarkPushed(
        recordType: String,
        recordId: String,
        pushedLocalRevision: UInt64,
        pushedBlobHash: String?,
        systemFields: Data?
    ) -> Bool {
        guard let engine else { return false }
        return recordType.withCString { ct in
            recordId.withCString { cid in
                withOptionalCString(pushedBlobHash) { chash in
                    if let systemFields {
                        return systemFields.withUnsafeBytes { raw in
                            let ptr = raw.baseAddress?.assumingMemoryBound(to: UInt8.self)
                            return notator_sync_mark_pushed(
                                engine,
                                ct,
                                cid,
                                pushedLocalRevision,
                                chash,
                                ptr,
                                systemFields.count
                            )
                        }
                    } else {
                        return notator_sync_mark_pushed(
                            engine,
                            ct,
                            cid,
                            pushedLocalRevision,
                            chash,
                            nil,
                            0
                        )
                    }
                }
            }
        }
    }

    public func syncApplyRemoteBatch(
        changes: [RemoteSyncChangeDTO],
        blobs: [Data]
    ) -> SyncApplySummaryDTO? {
        guard let engine,
              let jsonData = try? JSONEncoder().encode(changes),
              let jsonStr = String(data: jsonData, encoding: .utf8)
        else { return nil }

        // Pin every Data buffer in a single contiguous array so raw pointers remain valid across the C call.
        var combined = Data()
        var ranges: [(offset: Int, length: Int)] = []
        ranges.reserveCapacity(blobs.count)
        for blob in blobs {
            let offset = combined.count
            combined.append(blob)
            ranges.append((offset, blob.count))
        }

        let summaryJson: String? = combined.withUnsafeBytes { raw in
            let base = raw.baseAddress?.assumingMemoryBound(to: UInt8.self)
            var slices: [NotatorBlobSlice] = ranges.map { range in
                if let base, range.length > 0 {
                    NotatorBlobSlice(ptr: base.advanced(by: range.offset), len: range.length)
                } else {
                    NotatorBlobSlice(ptr: nil, len: 0)
                }
            }
            return jsonStr.withCString { cJson in
                slices.withUnsafeBufferPointer { buf in
                    takeString(
                        notator_sync_apply_remote_batch_json(
                            engine,
                            cJson,
                            buf.baseAddress,
                            buf.count
                        )
                    )
                }
            }
        }

        guard let summaryJson else { return nil }
        return decode(SyncApplySummaryDTO.self, from: summaryJson)
    }

    @discardableResult
    public func syncResetCloudMetadata(markAllDirty: Bool) -> Bool {
        guard let engine else { return false }
        return notator_sync_reset_cloud_metadata(engine, markAllDirty)
    }

    private func takeByteBuf(_ buf: NotatorByteBuf) -> Data? {
        defer { notator_byte_buf_free(buf) }
        guard buf.found != 0 else { return nil }
        guard let ptr = buf.ptr, buf.len > 0 else { return Data() }
        return Data(bytes: ptr, count: buf.len)
    }

    public func pageInfo(id: String) -> PageSummary? {
        guard let engine,
              let json = id.withCString({ takeString(notator_page_info_json(engine, $0)) })
        else { return nil }
        return decode(PageSummary.self, from: json)
    }

    // MARK: - 240Hz Ink, Smoothing, Prediction, Estimation Patch & Gestures

    public func setBrush(_ config: NotatorBrushConfig) {
        guard let engine else { return }
        notator_set_brush(engine, config)
    }

    public func strokeBegin(_ sample: NotatorInputSample, zoom: CGFloat = 1) -> NotatorStrokeUpdateResult {
        guard let engine else { return Self.emptyUpdateResult }
        return notator_stroke_begin_at_zoom(engine, sample, Float(zoom))
    }

    public func strokeAppend(_ samples: [NotatorInputSample]) -> NotatorStrokeUpdateResult {
        guard let engine, !samples.isEmpty else { return Self.emptyUpdateResult }
        return samples.withUnsafeBufferPointer { buf in
            guard let base = buf.baseAddress else { return Self.emptyUpdateResult }
            return notator_stroke_append(engine, base, buf.count)
        }
    }

    public func strokeSetPredicted(_ samples: [NotatorInputSample]) -> NotatorStrokeUpdateResult {
        guard let engine else { return Self.emptyUpdateResult }
        if samples.isEmpty {
            return notator_stroke_set_predicted(engine, nil, 0)
        }
        return samples.withUnsafeBufferPointer { buf in
            notator_stroke_set_predicted(engine, buf.baseAddress, buf.count)
        }
    }

    public func updateEstimatedSample(_ sample: NotatorInputSample) -> NotatorRect {
        guard let engine else { return Self.emptyRect }
        return notator_update_estimated_sample(engine, sample)
    }

    public func updateEstimatedSamples(_ samples: [NotatorInputSample]) -> NotatorEstimationUpdateResult {
        guard let engine, !samples.isEmpty else { return Self.emptyEstimationResult }
        return samples.withUnsafeBufferPointer { buf in
            guard let base = buf.baseAddress else { return Self.emptyEstimationResult }
            return notator_update_estimated_samples(engine, base, buf.count)
        }
    }

    public func strokeHoldSnap() -> NotatorStrokeUpdateResult {
        guard let engine else { return Self.emptyUpdateResult }
        return notator_stroke_hold_snap(engine)
    }

    public func strokeHoldSnapEx(
        snapAngles: Bool,
        snapToGrid: Bool,
        gridSpacingPt: Float
    ) -> NotatorStrokeUpdateResult {
        guard let engine else { return Self.emptyUpdateResult }
        return notator_stroke_hold_snap_ex(engine, snapAngles, snapToGrid, gridSpacingPt)
    }

    public func strokeEnd() -> NotatorStrokeUpdateResult {
        guard let engine else { return Self.emptyUpdateResult }
        return notator_stroke_end(engine)
    }

    public func strokeCancel() -> NotatorRect {
        guard let engine else { return Self.emptyRect }
        return notator_stroke_cancel(engine)
    }

    // MARK: - Zero-Copy Vertex Buffer Accessors

    public func activeStrokeIsHighlighter() -> Bool {
        guard let engine else { return false }
        return notator_active_is_highlighter(engine)
    }

    func activeVertexPrefix(revision: inout UInt64) -> Int {
        guard let engine else {
            revision = 0
            return 0
        }
        return notator_active_vertex_prefix(engine, &revision)
    }

    public func withActiveVertices(_ body: (UnsafeBufferPointer<NotatorInkVertex>) -> Void) {
        guard let engine else {
            body(UnsafeBufferPointer(start: nil, count: 0))
            return
        }
        var count: Int = 0
        let ptr = notator_active_vertices(engine, &count)
        body(UnsafeBufferPointer(start: ptr, count: ptr != nil ? count : 0))
    }

    public func withPredictedVertices(_ body: (UnsafeBufferPointer<NotatorInkVertex>) -> Void) {
        guard let engine else {
            body(UnsafeBufferPointer(start: nil, count: 0))
            return
        }
        var count: Int = 0
        let ptr = notator_predicted_vertices(engine, &count)
        body(UnsafeBufferPointer(start: ptr, count: ptr != nil ? count : 0))
    }

    public func withScribbleHighlightVertices(_ body: (UnsafeBufferPointer<NotatorInkVertex>) -> Void) {
        guard let engine else {
            body(UnsafeBufferPointer(start: nil, count: 0))
            return
        }
        var count: Int = 0
        let ptr = notator_scribble_highlight_vertices(engine, &count)
        body(UnsafeBufferPointer(start: ptr, count: ptr != nil ? count : 0))
    }

    public func withLastCommittedStrokeVertices(_ body: (UnsafeBufferPointer<NotatorInkVertex>) -> Void) {
        guard let engine else {
            body(UnsafeBufferPointer(start: nil, count: 0))
            return
        }
        var count: Int = 0
        let ptr = notator_last_committed_stroke_vertices(engine, &count)
        body(UnsafeBufferPointer(start: ptr, count: ptr != nil ? count : 0))
    }

    public func lastCommittedStrokeIsHighlighter() -> Bool {
        guard let engine else { return false }
        return notator_last_committed_stroke_is_highlighter(engine)
    }

    public func snapshotScribbleHighlightVertices() -> [NotatorInkVertex] {
        var result: [NotatorInkVertex] = []
        withScribbleHighlightVertices { buf in
            result = Array(buf)
        }
        return result
    }

    public func withRectVertices(
        rect: NotatorRect,
        pass: NotatorRenderPass,
        _ body: (UnsafeBufferPointer<NotatorInkVertex>) -> Void
    ) {
        guard let engine else {
            body(UnsafeBufferPointer(start: nil, count: 0))
            return
        }
        var count: Int = 0
        let ptr = notator_query_rect_vertices(engine, rect, pass, &count)
        body(UnsafeBufferPointer(start: ptr, count: ptr != nil ? count : 0))
    }

    public func withPageRectVertices(
        pageId: String,
        rect: NotatorRect,
        pass: NotatorRenderPass,
        _ body: (UnsafeBufferPointer<NotatorInkVertex>) -> Void
    ) {
        guard let engine else {
            body(UnsafeBufferPointer(start: nil, count: 0))
            return
        }
        pageId.withCString { cid in
            var count: Int = 0
            let ptr = notator_query_page_rect_vertices(engine, cid, rect, pass, &count)
            body(UnsafeBufferPointer(start: ptr, count: ptr != nil ? count : 0))
        }
    }

    public func withHoverHitVertices(
        x: Float,
        y: Float,
        radiusPt: Float,
        _ body: (UnsafeBufferPointer<NotatorInkVertex>) -> Void
    ) {
        guard let engine else {
            body(UnsafeBufferPointer(start: nil, count: 0))
            return
        }
        var count: Int = 0
        let ptr = notator_hover_hit_vertices(engine, x, y, radiusPt, &count)
        body(UnsafeBufferPointer(start: ptr, count: ptr != nil ? count : 0))
    }

    public func copyThumbnailVertices(pageId: String, pass: NotatorRenderPass) -> [NotatorInkVertex] {
        guard let engine else { return [] }
        return pageId.withCString { cid in
            var count: Int = 0
            guard let ptr = notator_page_thumbnail_vertices(engine, cid, pass, &count), count > 0 else {
                return []
            }
            return Array(UnsafeBufferPointer(start: ptr, count: count))
        }
    }

    // MARK: - Lasso Selection

    public func withLassoOutlinePoints(_ body: (UnsafeBufferPointer<NotatorPoint2D>) -> Void) {
        guard let engine else {
            body(UnsafeBufferPointer(start: nil, count: 0))
            return
        }
        var count: Int = 0
        let ptr = notator_lasso_outline_points(engine, &count)
        body(UnsafeBufferPointer(start: ptr, count: ptr != nil ? count : 0))
    }

    public func lassoSelectedCount() -> UInt32 {
        guard let engine else { return 0 }
        return notator_lasso_selected_count(engine)
    }

    public func lassoSelectedBounds() -> NotatorRect {
        guard let engine else { return Self.emptyRect }
        return notator_lasso_selected_bounds(engine)
    }

    public func lassoTranslate(dx: Float, dy: Float) -> NotatorRect {
        guard let engine else { return Self.emptyRect }
        return notator_lasso_translate(engine, dx, dy)
    }

    public func lassoTransform(
        pivotX: Float,
        pivotY: Float,
        scaleX: Float,
        scaleY: Float,
        rotationRad: Float,
        dx: Float,
        dy: Float
    ) -> NotatorRect {
        guard let engine else { return Self.emptyRect }
        return notator_lasso_transform(engine, pivotX, pivotY, scaleX, scaleY, rotationRad, dx, dy)
    }

    public func lassoRecolor(r: Float, g: Float, b: Float, a: Float) -> NotatorRect {
        guard let engine else { return Self.emptyRect }
        return notator_lasso_recolor(engine, r, g, b, a)
    }

    @discardableResult
    public func lassoCopy() -> UInt32 {
        guard let engine else { return 0 }
        return notator_lasso_copy(engine)
    }

    public func lassoHasClipboard() -> Bool {
        guard let engine else { return false }
        return notator_lasso_has_clipboard(engine)
    }

    public func lassoDuplicate(offsetX: Float, offsetY: Float) -> NotatorRect {
        guard let engine else { return Self.emptyRect }
        return notator_lasso_duplicate(engine, offsetX, offsetY)
    }

    public func lassoPaste(centerX: Float, centerY: Float) -> NotatorRect {
        guard let engine else { return Self.emptyRect }
        return notator_lasso_paste(engine, centerX, centerY)
    }

    @discardableResult
    public func lassoCommitTransform() -> Bool {
        guard let engine else { return false }
        return notator_lasso_commit_transform(engine)
    }

    public func lassoDeleteSelected() -> NotatorRect {
        guard let engine else { return Self.emptyRect }
        return notator_lasso_delete_selected(engine)
    }

    public func lassoClear() {
        guard let engine else { return }
        notator_lasso_clear(engine)
    }

    // MARK: - Undo / Redo & Page Utilities

    public func canUndo() -> Bool {
        guard let engine else { return false }
        return notator_can_undo(engine)
    }

    public func canRedo() -> Bool {
        guard let engine else { return false }
        return notator_can_redo(engine)
    }

    public func undo() -> NotatorRect {
        guard let engine else { return Self.emptyRect }
        return notator_undo(engine)
    }

    public func redo() -> NotatorRect {
        guard let engine else { return Self.emptyRect }
        return notator_redo(engine)
    }

    func insertSpace(on page: PageSummary, at y: Float) -> NotatorRect {
        guard let engine else { return Self.emptyRect }
        let lineHeight = Float(WritingStripPageMetrics.metrics(for: page).lineHeight)
        return page.id.withCString { notator_page_insert_space(engine, $0, y, lineHeight, page.heightPoints) }
    }

    public func clearPage() -> NotatorRect {
        guard let engine else { return Self.emptyRect }
        return notator_page_clear(engine)
    }

    public func pageStrokeCount() -> UInt32 {
        guard let engine else { return 0 }
        return notator_page_stroke_count(engine)
    }

    public func pageEncodedByteSize() -> UInt64 {
        guard let engine else { return 0 }
        return notator_page_encoded_byte_size(engine)
    }

    public func exportPageStrokes(pageId: String) -> ExportPageData? {
        guard let engine,
              let json = pageId.withCString({ takeString(notator_page_export_strokes_json(engine, $0)) })
        else { return nil }
        return decode(ExportPageData.self, from: json)
    }

    // MARK: - Helpers

    private static let emptyRect = NotatorRect(min_x: 0, min_y: 0, max_x: -1, max_y: -1)

    private static let emptyUpdateResult = NotatorStrokeUpdateResult(
        dirty_rect: emptyRect,
        active_vertex_count: 0,
        predicted_vertex_count: 0,
        scribble_target_count: 0,
        snapped_shape: NOTATOR_SHAPE_NONE,
        scribble_active: 0,
        committed_changed: 0,
        erased_by_scribble: 0,
        _pad: 0
    )

    private static let emptyEstimationResult = NotatorEstimationUpdateResult(
        dirty_rect: emptyRect,
        committed_changed: 0,
        active_changed: 0,
        _pad: (0, 0, 0, 0, 0, 0)
    )

    private func takeString(_ ptr: UnsafeMutablePointer<CChar>?) -> String? {
        guard let ptr else { return nil }
        defer { notator_string_free(ptr) }
        return String(cString: ptr)
    }

    private func withOptionalCString<R>(_ value: String?, _ body: (UnsafePointer<CChar>?) -> R) -> R {
        if let value {
            return value.withCString { body($0) }
        }
        return body(nil)
    }

    private func decode<T: Decodable>(_ type: T.Type, from json: String) -> T? {
        guard let data = json.data(using: .utf8) else { return nil }
        do {
            return try decoder.decode(type, from: data)
        } catch {
            Self.logger.error("JSON decode failed for \(String(describing: type), privacy: .public): \(error.localizedDescription, privacy: .public)")
            return nil
        }
    }

    private static func defaultDatabaseURL() -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return base
            .appendingPathComponent("Notator", isDirectory: true)
            .appendingPathComponent("notator.sqlite")
    }
}

// Rust retains immutable point buffers, never the engine. Each draw owns its callback context.
final class InkSnapshot: @unchecked Sendable {
    private let raw: OpaquePointer

    fileprivate init(_ raw: OpaquePointer) { self.raw = raw }

    deinit { notator_snapshot_free(raw) }

    private final class Painter {
        let cg: CGContext
        let dark: Bool

        init(_ cg: CGContext, dark: Bool) {
            self.cg = cg
            self.dark = dark
        }

        func paint(_ color: UnsafePointer<Float>, _ marker: Bool,
                   _ points: UnsafeBufferPointer<NotatorPoint2D>, _ width: Float) {
            let rgb = marker ? (color[0], color[1], color[2]) :
                NotatorTokens.adaptInkRGB(r: color[0], g: color[1], b: color[2], paperIsDark: dark)
            cg.setBlendMode(marker ? (dark ? .screen : .multiply) : .normal)
            cg.setStrokeColor(red: CGFloat(rgb.0), green: CGFloat(rgb.1), blue: CGFloat(rgb.2), alpha: CGFloat(color[3]))
            cg.setLineWidth(max(0.5, CGFloat(width)))
            let start = CGPoint(x: CGFloat(points[0].x), y: CGFloat(points[0].y))
            cg.move(to: start)
            if points.count == 1 { cg.addLine(to: start) }
            for point in points.dropFirst() {
                cg.addLine(to: CGPoint(x: CGFloat(point.x), y: CGFloat(point.y)))
            }
            cg.strokePath()
        }
    }

    func draw(in cg: CGContext, dark: Bool) -> Bool {
        cg.saveGState()
        defer { cg.restoreGState() }
        cg.setLineCap(.round)
        cg.setLineJoin(.round)
        let painter = Painter(cg, dark: dark)
        return withExtendedLifetime(painter) {
            notator_snapshot_draw(raw, Unmanaged.passUnretained(painter).toOpaque()) { ctx, color, marker, ptr, count, width in
                guard let ctx, let color, let ptr, count > 0 else { return }
                Unmanaged<Painter>.fromOpaque(ctx).takeUnretainedValue().paint(
                    color, marker, UnsafeBufferPointer(start: ptr, count: count), width
                )
            }
        }
    }
}

extension NotatorBridge {
    func snapshot(pageID: String) -> InkSnapshot? {
        guard let engine else { return nil }
        return pageID.withCString { notator_snapshot_new(engine, $0).map(InkSnapshot.init) }
    }

    func addAgentInk(page: PageSummary, paths: [[[Float]]], region: CGRect? = nil) -> NotatorRect? {
        guard let engine, (1...32).contains(paths.count) else { return nil }
        var points: [NotatorPoint2D] = []
        var lengths: [UInt32] = []
        let size = NotatorPoint2D(x: page.canvasWidthPoints, y: page.heightPoints)
        let bounds = CGRect(x: 0, y: 0, width: CGFloat(size.x), height: CGFloat(size.y))
        let target = region ?? bounds
        guard !target.isEmpty, bounds.contains(target) else { return nil }
        for path in paths {
            guard (2...512).contains(path.count), points.count + path.count <= 1024 else { return nil }
            lengths.append(UInt32(path.count))
            for point in path {
                guard point.count == 2, (0...1).contains(point[0]), (0...1).contains(point[1]) else { return nil }
                points.append(NotatorPoint2D(
                    x: Float(target.minX + CGFloat(point[0]) * target.width),
                    y: Float(target.minY + CGFloat(point[1]) * target.height)
                ))
            }
        }
        let dirty = page.id.withCString { notator_add_agent_ink(engine, $0, size, points, points.count, lengths, lengths.count) }
        return dirty.cgRect.isNull ? nil : dirty
    }
}
