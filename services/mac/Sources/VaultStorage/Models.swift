import Foundation

public enum StorageError: Error, Equatable, Sendable {
    case invalidInput
    case tooLarge
    case manifestConflict
    case chunkConflict
    case missingChunks
    case uploadNotFound
    case integrityFailure
    case insufficientSpace
    case unavailable
    case lockUnavailable
    case exportFailed

    public var code: String {
        switch self {
        case .invalidInput: "invalid_input"
        case .tooLarge: "too_large"
        case .manifestConflict, .chunkConflict: "conflict"
        case .missingChunks: "missing_chunks"
        case .uploadNotFound: "not_found"
        case .integrityFailure: "invalid_content"
        case .insufficientSpace: "insufficient_space"
        case .unavailable: "storage_unavailable"
        case .lockUnavailable: "storage_unavailable"
        case .exportFailed: "export_failed"
        }
    }

    public var httpStatus: Int {
        switch self {
        case .invalidInput: 400
        case .tooLarge: 413
        case .manifestConflict, .chunkConflict, .missingChunks: 409
        case .uploadNotFound: 404
        case .integrityFailure: 422
        case .insufficientSpace: 507
        case .unavailable, .lockUnavailable: 503
        case .exportFailed: 500
        }
    }
}

public enum UploadState: String, Codable, Sendable {
    case receiving = "RECEIVING"
    case durable = "DURABLE"
    case failedIntegrity = "FAILED_INTEGRITY"
}

public struct SessionResponse: Codable, Equatable, Sendable {
    public let ownerId: String
    public let publicKey: String

    public init(ownerId: String, publicKey: String) {
        self.ownerId = ownerId
        self.publicKey = publicKey
    }
}

public struct DurableReceipt: Codable, Equatable, Sendable {
    public let payload: String
    public let signature: String

    public init(payload: String, signature: String) {
        self.payload = payload
        self.signature = signature
    }
}

public struct UploadStatus: Codable, Equatable, Sendable {
    public let uploadId: UUID
    public let sha256: String
    public let size: Int
    public let chunkSize: Int
    public let received: [Int]
    public let state: UploadState
    public let receipt: DurableReceipt?

    public init(
        uploadId: UUID,
        sha256: String,
        size: Int,
        chunkSize: Int,
        received: [Int],
        state: UploadState,
        receipt: DurableReceipt?
    ) {
        self.uploadId = uploadId
        self.sha256 = sha256
        self.size = size
        self.chunkSize = chunkSize
        self.received = received
        self.state = state
        self.receipt = receipt
    }
}

public struct VerifiedExport: Codable, Equatable, Sendable {
    public let uploadId: UUID
    public let objectId: UUID
    public let sha256: String
    public let size: Int
}

public struct ChunkAck: Codable, Equatable, Sendable {
    public let index: Int

    public init(index: Int) {
        self.index = index
    }
}
