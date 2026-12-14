import Foundation

public struct PendingSyncChangeDTO: Codable, Equatable, Sendable {
    public let recordType: String
    public let recordId: String
    public let isDeleted: Bool
    public let localRevision: UInt64
    public let payloadJson: String
    public let hasBlob: Bool
    public let blobHash: String?
    public let hasSystemFields: Bool

    enum CodingKeys: String, CodingKey {
        case recordType = "record_type"
        case recordId = "record_id"
        case isDeleted = "is_deleted"
        case localRevision = "local_revision"
        case payloadJson = "payload_json"
        case hasBlob = "has_blob"
        case blobHash = "blob_hash"
        case hasSystemFields = "has_system_fields"
    }
}

public struct RemoteSyncChangeDTO: Codable, Equatable, Sendable {
    public let recordType: String
    public let recordId: String
    public let isDeleted: Bool
    public let payloadJson: String
    public let blobIndex: Int?
    public let systemFieldsIndex: Int?

    public init(
        recordType: String,
        recordId: String,
        isDeleted: Bool,
        payloadJson: String = "",
        blobIndex: Int? = nil,
        systemFieldsIndex: Int? = nil
    ) {
        self.recordType = recordType
        self.recordId = recordId
        self.isDeleted = isDeleted
        self.payloadJson = payloadJson
        self.blobIndex = blobIndex
        self.systemFieldsIndex = systemFieldsIndex
    }

    enum CodingKeys: String, CodingKey {
        case recordType = "record_type"
        case recordId = "record_id"
        case isDeleted = "is_deleted"
        case payloadJson = "payload_json"
        case blobIndex = "blob_index"
        case systemFieldsIndex = "system_fields_index"
    }
}

public struct SyncApplySummaryDTO: Codable, Equatable, Sendable {
    public let affectedNotebookIds: [String]
    public let affectedPageIds: [String]
    public let affectedScratchNotebookIds: [String]
    public let conflictCopyPageIds: [String]
    public let replacedAutoBlankNotebookId: String?
    public let deferredCount: UInt32
    public let libraryChanged: Bool

    enum CodingKeys: String, CodingKey {
        case affectedNotebookIds = "affected_notebook_ids"
        case affectedPageIds = "affected_page_ids"
        case affectedScratchNotebookIds = "affected_scratch_notebook_ids"
        case conflictCopyPageIds = "conflict_copy_page_ids"
        case replacedAutoBlankNotebookId = "replaced_auto_blank_notebook_id"
        case deferredCount = "deferred_count"
        case libraryChanged = "library_changed"
    }
}

public struct SyncedPDFAssetRecord: Codable, Equatable, Sendable {
    public let assetId: String
    public let sha256: String
    public let byteSize: Int64
    public let pageCount: Int32
    public let localState: Int32
    public let createdAt: Int64

    enum CodingKeys: String, CodingKey {
        case assetId = "asset_id"
        case sha256
        case byteSize = "byte_size"
        case pageCount = "page_count"
        case localState = "local_state"
        case createdAt = "created_at"
    }
}

/// Calm, sparse status exposed to the Library sidebar footer (never shown on the writing canvas).
public enum CloudSyncStatus: Equatable, Sendable {
    case disabled
    case idle
    case syncing
    case synced(Date)
    case signedOut
    case quotaExceeded
    case offline
    case accountMismatch
    case error(String)

    public var sidebarLabel: String? {
        switch self {
        case .disabled, .idle:
            nil
        case .syncing:
            "Syncing with iCloud…"
        case .synced:
            "iCloud Synced"
        case .signedOut:
            "Sign in to iCloud to sync"
        case .quotaExceeded:
            "iCloud storage full"
        case .offline:
            "Offline — saved on iPad"
        case .accountMismatch:
            "Different iCloud account — sync paused"
        case .error:
            "iCloud sync paused"
        }
    }

    public var systemImage: String {
        switch self {
        case .disabled, .idle, .synced:
            "icloud"
        case .syncing:
            "arrow.triangle.2.circlepath.icloud"
        case .signedOut, .offline:
            "icloud.slash"
        case .accountMismatch:
            "person.crop.circle.badge.exclamationmark"
        case .quotaExceeded, .error:
            "exclamationmark.icloud"
        }
    }
}
