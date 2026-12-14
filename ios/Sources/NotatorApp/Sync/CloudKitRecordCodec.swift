import CloudKit
import Foundation

public enum CloudKitCodecError: LocalizedError, Sendable {
    case missingBlobForUpload(recordType: String, recordId: String)
    case missingPDFFileForUpload(assetId: String)
    case unreadableStrokeAsset(recordType: String, recordId: String)
    case missingStrokePayload(recordType: String, recordId: String)

    public var errorDescription: String? {
        switch self {
        case .missingBlobForUpload(let recordType, let recordId):
            "Missing stroke blob while encoding \(recordType) \(recordId) for CloudKit upload."
        case .missingPDFFileForUpload(let assetId):
            "Missing local PDF file for PDFAsset \(assetId) while encoding for CloudKit upload."
        case .unreadableStrokeAsset(let recordType, let recordId):
            "CloudKit CKAsset for \(recordType) \(recordId) could not be read from disk."
        case .missingStrokePayload(let recordType, let recordId):
            "CloudKit record \(recordType) \(recordId) is missing required stroke data or strokesHash."
        }
    }
}

/// Pure, unit-testable `CKRecord` <-> Notator sync DTO serializer.
///
/// Maps all 7 CloudKit record types (`Folder`, `Tag`, `PDFAsset`, `Notebook`, `NotebookTag`,
/// `Page`, `ScratchSheet`) in the `NotatorLibrary` private zone, storing `strokes_blob` inline
/// up to `inlineBlobLimitBytes` (256 KB) and spilling larger payloads to `CKAsset`.
public enum CloudKitRecordCodec {
    public static let zoneID = CKRecordZone.ID(zoneName: "NotatorLibrary", ownerName: CKCurrentUserDefaultName)
    public static let inlineBlobLimitBytes = 256 * 1024

    struct FolderPayload: Codable {
        let name: String
        let createdAt: Int64
        let updatedAt: Int64
        let updatedAtMs: Int64

        enum CodingKeys: String, CodingKey {
            case name
            case createdAt = "created_at"
            case updatedAt = "updated_at"
            case updatedAtMs = "updated_at_ms"
        }
    }

    struct TagPayload: Codable {
        let name: String
        let normalizedName: String
        let updatedAtMs: Int64

        enum CodingKeys: String, CodingKey {
            case name
            case normalizedName = "normalized_name"
            case updatedAtMs = "updated_at_ms"
        }
    }

    struct PDFAssetPayload: Codable {
        let sha256: String
        let byteSize: Int64
        let pageCount: Int32
        let createdAt: Int64

        enum CodingKeys: String, CodingKey {
            case sha256
            case byteSize = "byte_size"
            case pageCount = "page_count"
            case createdAt = "created_at"
        }
    }

    struct NotebookPayload: Codable {
        let title: String
        let folderId: String?
        let isPinned: Bool
        let createdAt: Int64
        let updatedAt: Int64
        let updatedAtMs: Int64

        enum CodingKeys: String, CodingKey {
            case title
            case folderId = "folder_id"
            case isPinned = "is_pinned"
            case createdAt = "created_at"
            case updatedAt = "updated_at"
            case updatedAtMs = "updated_at_ms"
        }
    }

    struct NotebookTagPayload: Codable {
        let notebookId: String
        let tagId: String
        let updatedAtMs: Int64

        enum CodingKeys: String, CodingKey {
            case notebookId = "notebook_id"
            case tagId = "tag_id"
            case updatedAtMs = "updated_at_ms"
        }
    }

    struct PagePayload: Codable {
        let notebookId: String
        let orderRank: String
        let surface: UInt32
        let template: UInt32
        let widthPt: Float
        let heightPt: Float
        let rightMarginPt: Float
        let pdfAssetId: String?
        let pdfPageIndex: Int32?
        let updatedAt: Int64
        let updatedAtMs: Int64
        let strokesHash: String

        enum CodingKeys: String, CodingKey {
            case notebookId = "notebook_id"
            case orderRank = "order_rank"
            case surface, template
            case widthPt = "width_pt"
            case heightPt = "height_pt"
            case rightMarginPt = "right_margin_pt"
            case pdfAssetId = "pdf_asset_id"
            case pdfPageIndex = "pdf_page_index"
            case updatedAt = "updated_at"
            case updatedAtMs = "updated_at_ms"
            case strokesHash = "strokes_hash"
        }
    }

    struct ScratchSheetPayload: Codable {
        let notebookId: String
        let widthPt: Float
        let heightPt: Float
        let updatedAt: Int64
        let updatedAtMs: Int64
        let strokesHash: String

        enum CodingKeys: String, CodingKey {
            case notebookId = "notebook_id"
            case widthPt = "width_pt"
            case heightPt = "height_pt"
            case updatedAt = "updated_at"
            case updatedAtMs = "updated_at_ms"
            case strokesHash = "strokes_hash"
        }
    }

    public static func encodeSystemFields(of record: CKRecord) -> Data {
        let archiver = NSKeyedArchiver(requiringSecureCoding: true)
        record.encodeSystemFields(with: archiver)
        archiver.finishEncoding()
        return archiver.encodedData
    }

    public static func makeBaseRecord(
        recordType: String,
        recordId: String,
        systemFields: Data?,
        zoneID: CKRecordZone.ID = Self.zoneID
    ) -> CKRecord {
        if let systemFields, !systemFields.isEmpty,
           let unarchiver = try? NSKeyedUnarchiver(forReadingFrom: systemFields) {
            unarchiver.requiresSecureCoding = true
            let decoded = CKRecord(coder: unarchiver)
            unarchiver.finishDecoding()
            if let decoded, decoded.recordType == recordType, decoded.recordID.recordName == recordId {
                return decoded
            }
        }
        return CKRecord(
            recordType: recordType,
            recordID: CKRecord.ID(recordName: recordId, zoneID: zoneID)
        )
    }

    /// Encodes a dirty local sync change into a `CKRecord` ready for `CKSyncEngine` upload.
    /// Returns any temporary asset file URLs created so the caller can clean them up after upload.
    public static func encodeCKRecord(
        from change: PendingSyncChangeDTO,
        blob: Data?,
        systemFields: Data?,
        pdfFileURL: URL? = nil,
        tempDirectory: URL = FileManager.default.temporaryDirectory,
        zoneID: CKRecordZone.ID = Self.zoneID
    ) throws -> (record: CKRecord, tempAssetURLs: [URL]) {
        let record = makeBaseRecord(
            recordType: change.recordType,
            recordId: change.recordId,
            systemFields: systemFields,
            zoneID: zoneID
        )
        let payloadData = Data(change.payloadJson.utf8)
        let decoder = JSONDecoder()
        var tempURLs: [URL] = []

        switch change.recordType {
        case "Folder":
            let p = try decoder.decode(FolderPayload.self, from: payloadData)
            record["name"] = p.name as CKRecordValue
            record["createdAt"] = p.createdAt as CKRecordValue
            record["updatedAt"] = p.updatedAt as CKRecordValue
            record["updatedAtMs"] = p.updatedAtMs as CKRecordValue
            record["schemaVersion"] = Int64(2) as CKRecordValue

        case "Tag":
            let p = try decoder.decode(TagPayload.self, from: payloadData)
            record["name"] = p.name as CKRecordValue
            record["normalizedName"] = p.normalizedName as CKRecordValue
            record["updatedAtMs"] = p.updatedAtMs as CKRecordValue

        case "PDFAsset":
            let p = try decoder.decode(PDFAssetPayload.self, from: payloadData)
            guard let pdfFileURL, FileManager.default.fileExists(atPath: pdfFileURL.path) else {
                throw CloudKitCodecError.missingPDFFileForUpload(assetId: change.recordId)
            }
            record["sha256"] = p.sha256 as CKRecordValue
            record["byteSize"] = p.byteSize as CKRecordValue
            record["pageCount"] = Int64(p.pageCount) as CKRecordValue
            record["createdAt"] = p.createdAt as CKRecordValue
            record["fileAsset"] = CKAsset(fileURL: pdfFileURL)

        case "Notebook":
            let p = try decoder.decode(NotebookPayload.self, from: payloadData)
            record["title"] = p.title as CKRecordValue
            record["folderId"] = p.folderId as CKRecordValue?
            record["isPinned"] = Int64(p.isPinned ? 1 : 0) as CKRecordValue
            record["createdAt"] = p.createdAt as CKRecordValue
            record["updatedAt"] = p.updatedAt as CKRecordValue
            record["updatedAtMs"] = p.updatedAtMs as CKRecordValue
            record["schemaVersion"] = Int64(2) as CKRecordValue

        case "NotebookTag":
            let p = try decoder.decode(NotebookTagPayload.self, from: payloadData)
            record["notebookId"] = p.notebookId as CKRecordValue
            record["tagId"] = p.tagId as CKRecordValue
            record["updatedAtMs"] = p.updatedAtMs as CKRecordValue

        case "Page":
            let p = try decoder.decode(PagePayload.self, from: payloadData)
            record["notebookId"] = p.notebookId as CKRecordValue
            record["orderRank"] = p.orderRank as CKRecordValue
            record["surface"] = Int64(p.surface) as CKRecordValue
            record["template"] = Int64(p.template) as CKRecordValue
            record["widthPt"] = Double(p.widthPt) as CKRecordValue
            record["heightPt"] = Double(p.heightPt) as CKRecordValue
            record["rightMarginPt"] = Double(p.rightMarginPt) as CKRecordValue
            record["pdfAssetId"] = p.pdfAssetId as CKRecordValue?
            record["pdfPageIndex"] = p.pdfPageIndex.map { Int64($0) } as CKRecordValue?
            record["updatedAt"] = p.updatedAt as CKRecordValue
            record["updatedAtMs"] = p.updatedAtMs as CKRecordValue
            record["strokesHash"] = p.strokesHash as CKRecordValue
            record["codecVersion"] = Int64(3) as CKRecordValue
            guard let strokeBlob = blob else {
                throw CloudKitCodecError.missingBlobForUpload(recordType: "Page", recordId: change.recordId)
            }
            try attachStrokeBlob(strokeBlob, to: record, tempDirectory: tempDirectory, tempURLs: &tempURLs)

        case "ScratchSheet":
            let p = try decoder.decode(ScratchSheetPayload.self, from: payloadData)
            record["notebookId"] = p.notebookId as CKRecordValue
            record["widthPt"] = Double(p.widthPt) as CKRecordValue
            record["heightPt"] = Double(p.heightPt) as CKRecordValue
            record["updatedAt"] = p.updatedAt as CKRecordValue
            record["updatedAtMs"] = p.updatedAtMs as CKRecordValue
            record["strokesHash"] = p.strokesHash as CKRecordValue
            guard let strokeBlob = blob else {
                throw CloudKitCodecError.missingBlobForUpload(recordType: "ScratchSheet", recordId: change.recordId)
            }
            try attachStrokeBlob(strokeBlob, to: record, tempDirectory: tempDirectory, tempURLs: &tempURLs)

        default:
            break
        }

        return (record, tempURLs)
    }

    private static func attachStrokeBlob(
        _ data: Data,
        to record: CKRecord,
        tempDirectory: URL,
        tempURLs: inout [URL]
    ) throws {
        if data.count <= inlineBlobLimitBytes {
            record["strokesData"] = data as CKRecordValue
            record["strokesAsset"] = nil
        } else {
            let assetDir = tempDirectory.appendingPathComponent("notator-ck-assets", isDirectory: true)
            try FileManager.default.createDirectory(at: assetDir, withIntermediateDirectories: true)
            let fileURL = assetDir.appendingPathComponent("\(record.recordID.recordName)-\(UUID().uuidString).ntr3")
            try data.write(to: fileURL, options: .atomic)
            record["strokesData"] = nil
            record["strokesAsset"] = CKAsset(fileURL: fileURL)
            tempURLs.append(fileURL)
        }
    }

    /// Decodes a fetched `CKRecord` into a `RemoteSyncChangeDTO` plus optional stroke blob and
    /// archived `ck_system_fields`. For `PDFAsset`, also returns the downloaded `CKAsset.fileURL`.
    public static func decodeCKRecord(
        _ record: CKRecord
    ) throws -> (change: RemoteSyncChangeDTO, blob: Data?, systemFields: Data, pdfAssetFileURL: URL?)? {
        let encoder = JSONEncoder()
        let sysFields = encodeSystemFields(of: record)
        let rid = record.recordID.recordName

        switch record.recordType {
        case "Folder":
            let payload = FolderPayload(
                name: (record["name"] as? String) ?? "Untitled Folder",
                createdAt: (record["createdAt"] as? Int64) ?? 0,
                updatedAt: (record["updatedAt"] as? Int64) ?? 0,
                updatedAtMs: (record["updatedAtMs"] as? Int64) ?? 0
            )
            let json = String(decoding: try encoder.encode(payload), as: UTF8.self)
            return (RemoteSyncChangeDTO(recordType: "Folder", recordId: rid, isDeleted: false, payloadJson: json), nil, sysFields, nil)

        case "Tag":
            let name = (record["name"] as? String) ?? ""
            let payload = TagPayload(
                name: name,
                normalizedName: (record["normalizedName"] as? String) ?? name.lowercased(),
                updatedAtMs: (record["updatedAtMs"] as? Int64) ?? 0
            )
            let json = String(decoding: try encoder.encode(payload), as: UTF8.self)
            return (RemoteSyncChangeDTO(recordType: "Tag", recordId: rid, isDeleted: false, payloadJson: json), nil, sysFields, nil)

        case "PDFAsset":
            let payload = PDFAssetPayload(
                sha256: (record["sha256"] as? String) ?? "",
                byteSize: (record["byteSize"] as? Int64) ?? 0,
                pageCount: Int32((record["pageCount"] as? Int64) ?? 0),
                createdAt: (record["createdAt"] as? Int64) ?? 0
            )
            let json = String(decoding: try encoder.encode(payload), as: UTF8.self)
            let fileURL = (record["fileAsset"] as? CKAsset)?.fileURL
            return (RemoteSyncChangeDTO(recordType: "PDFAsset", recordId: rid, isDeleted: false, payloadJson: json), nil, sysFields, fileURL)

        case "Notebook":
            let payload = NotebookPayload(
                title: (record["title"] as? String) ?? "Untitled Note",
                folderId: record["folderId"] as? String,
                isPinned: ((record["isPinned"] as? Int64) ?? 0) != 0,
                createdAt: (record["createdAt"] as? Int64) ?? 0,
                updatedAt: (record["updatedAt"] as? Int64) ?? 0,
                updatedAtMs: (record["updatedAtMs"] as? Int64) ?? 0
            )
            let json = String(decoding: try encoder.encode(payload), as: UTF8.self)
            return (RemoteSyncChangeDTO(recordType: "Notebook", recordId: rid, isDeleted: false, payloadJson: json), nil, sysFields, nil)

        case "NotebookTag":
            guard let nbId = record["notebookId"] as? String,
                  let tagId = record["tagId"] as? String else { return nil }
            let payload = NotebookTagPayload(
                notebookId: nbId,
                tagId: tagId,
                updatedAtMs: (record["updatedAtMs"] as? Int64) ?? 0
            )
            let json = String(decoding: try encoder.encode(payload), as: UTF8.self)
            return (RemoteSyncChangeDTO(recordType: "NotebookTag", recordId: rid, isDeleted: false, payloadJson: json), nil, sysFields, nil)

        case "Page":
            guard let nbId = record["notebookId"] as? String else { return nil }
            guard let strokesHash = record["strokesHash"] as? String, !strokesHash.isEmpty else {
                throw CloudKitCodecError.missingStrokePayload(recordType: "Page", recordId: rid)
            }
            let blob = try extractStrokeBlob(from: record)
            let payload = PagePayload(
                notebookId: nbId,
                orderRank: (record["orderRank"] as? String) ?? "",
                surface: UInt32(max(0, (record["surface"] as? Int64) ?? 0)),
                template: UInt32(max(0, (record["template"] as? Int64) ?? 1)),
                widthPt: Float((record["widthPt"] as? Double) ?? 612.0),
                heightPt: Float((record["heightPt"] as? Double) ?? 792.0),
                rightMarginPt: Float((record["rightMarginPt"] as? Double) ?? 0.0),
                pdfAssetId: record["pdfAssetId"] as? String,
                pdfPageIndex: (record["pdfPageIndex"] as? Int64).map { Int32($0) },
                updatedAt: (record["updatedAt"] as? Int64) ?? 0,
                updatedAtMs: (record["updatedAtMs"] as? Int64) ?? 0,
                strokesHash: strokesHash
            )
            let json = String(decoding: try encoder.encode(payload), as: UTF8.self)
            return (RemoteSyncChangeDTO(recordType: "Page", recordId: rid, isDeleted: false, payloadJson: json), blob, sysFields, nil)

        case "ScratchSheet":
            guard let nbId = record["notebookId"] as? String else { return nil }
            guard let strokesHash = record["strokesHash"] as? String, !strokesHash.isEmpty else {
                throw CloudKitCodecError.missingStrokePayload(recordType: "ScratchSheet", recordId: rid)
            }
            let blob = try extractStrokeBlob(from: record)
            let payload = ScratchSheetPayload(
                notebookId: nbId,
                widthPt: Float((record["widthPt"] as? Double) ?? 396.0),
                heightPt: Float((record["heightPt"] as? Double) ?? 612.0),
                updatedAt: (record["updatedAt"] as? Int64) ?? 0,
                updatedAtMs: (record["updatedAtMs"] as? Int64) ?? 0,
                strokesHash: strokesHash
            )
            let json = String(decoding: try encoder.encode(payload), as: UTF8.self)
            return (RemoteSyncChangeDTO(recordType: "ScratchSheet", recordId: rid, isDeleted: false, payloadJson: json), blob, sysFields, nil)

        default:
            return nil
        }
    }

    private static func extractStrokeBlob(from record: CKRecord) throws -> Data {
        if record["strokesAsset"] != nil {
            guard let asset = record["strokesAsset"] as? CKAsset,
                  let url = asset.fileURL else {
                throw CloudKitCodecError.unreadableStrokeAsset(
                    recordType: record.recordType,
                    recordId: record.recordID.recordName
                )
            }
            do {
                return try Data(contentsOf: url)
            } catch {
                throw CloudKitCodecError.unreadableStrokeAsset(
                    recordType: record.recordType,
                    recordId: record.recordID.recordName
                )
            }
        }
        guard let inlineData = record["strokesData"] as? Data else {
            throw CloudKitCodecError.missingStrokePayload(
                recordType: record.recordType,
                recordId: record.recordID.recordName
            )
        }
        return inlineData
    }
}
