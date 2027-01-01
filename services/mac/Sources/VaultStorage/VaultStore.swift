import CryptoKit
import Darwin
import Foundation

private let maximumObjectSize = 512 * 1_024 * 1_024
private let vaultChunkSize = 4 * 1_024 * 1_024
private let localOwnerID = "local-fixture"

enum StorageFaultPoint: Hashable {
    case beforeChunkDirectoryParentSync
    case beforeObjectDirectoryParentSync
    case afterChunkLinkBeforeDirectorySync
    case afterObjectLinkBeforeDirectorySync
    case beforeChunkRecoveryDirectorySync
    case beforeObjectRecoveryDirectorySync
    case afterChunkPublication
    case afterObjectPublication
}

final class StorageFaultInjector: @unchecked Sendable {
    private let lock = NSLock()
    private var pending: Set<StorageFaultPoint>

    init(failingOnceAt points: Set<StorageFaultPoint> = []) {
        pending = points
    }

    func hit(_ point: StorageFaultPoint) throws {
        lock.lock()
        let shouldFail = pending.remove(point) != nil
        lock.unlock()
        if shouldFail {
            throw StorageError.unavailable
        }
    }
}

private struct StoredUpload {
    let uploadID: UUID
    let requestID: UUID
    let sha256: String
    let size: Int
    let objectID: UUID
    let state: UploadState
    let receipt: DurableReceipt?
}

private struct StoredChunk {
    let index: Int
    let size: Int
    let sha256: String
}

private struct ReceiptPayload: Codable {
    let v: Int
    let ownerId: String
    let uploadId: UUID
    let objectId: UUID
    let sha256: String
    let size: Int
    let state: String
}

/// Local immutable object storage and upload ledger. One live instance owns the
/// root at a time; its process lock also protects offline verification/export.
public actor VaultStore {
    private let root: URL
    private let processLock: ProcessLock
    private let database: SQLiteDatabase
    private let signingKey: P256.Signing.PrivateKey
    private let faultInjector: StorageFaultInjector?
    private let ownerID: String

    public init(root: URL) throws {
        try self.init(root: root, faultInjector: nil)
    }

    public init(root: URL, ownerID: String) throws {
        try self.init(root: root, faultInjector: nil, ownerID: ownerID)
    }

    init(root: URL, faultInjector: StorageFaultInjector?, ownerID: String = localOwnerID) throws {
        guard root.isFileURL else {
            throw StorageError.invalidInput
        }
        let root = root.standardizedFileURL
        guard root.path != "/" else {
            throw StorageError.invalidInput
        }
        do {
            try ensurePrivateDirectory(root)
            let lock = try ProcessLock(url: root.appendingPathComponent("writer.lock"))
            let staging = root.appendingPathComponent("staging", isDirectory: true)
            let objects = root.appendingPathComponent("objects", isDirectory: true)
            try ensurePrivateDirectory(staging)
            try ensurePrivateDirectory(objects)

            let databaseURL = root.appendingPathComponent("vault.sqlite3")
            try ensureRegularFileOrMissing(databaseURL)
            let database = try SQLiteDatabase(url: databaseURL)
            guard chmod(databaseURL.path, mode_t(0o600)) == 0 else {
                throw FileSystemFailure(code: errno)
            }
            try Self.configure(database)
            let signingKey = try Self.loadOrCreateSigningKey(root: root)

            self.root = root
            processLock = lock
            self.database = database
            self.signingKey = signingKey
            self.faultInjector = faultInjector
            self.ownerID = ownerID
        } catch {
            throw mapStorageError(error)
        }
    }

    public func session() -> SessionResponse {
        SessionResponse(ownerId: ownerID, publicKey: base64URL(signingKey.publicKey.x963Representation))
    }

    public func create(requestId: UUID, sha256: String, size: Int) throws -> UploadStatus {
        do {
            guard Self.isValidDigest(sha256), size > 0 else {
                throw StorageError.invalidInput
            }
            guard size <= maximumObjectSize else {
                throw StorageError.tooLarge
            }

            if let existing = try upload(requestID: requestId) {
                guard existing.sha256 == sha256, existing.size == size else {
                    throw StorageError.manifestConflict
                }
                return try makeStatus(existing)
            }

            let uploadID = UUID()
            let candidateObjectID = UUID()
            if let object = try storedObject(sha256: sha256) {
                guard object.size == size else {
                    throw StorageError.integrityFailure
                }
                try verifyObject(sha256: sha256, size: size)
                let receipt = try makeReceipt(
                    uploadID: uploadID,
                    objectID: object.objectID,
                    sha256: sha256,
                    size: size
                )
                try database.transaction {
                    let statement = try database.statement(
                        "INSERT INTO uploads (upload_id, request_id, sha256, size, object_id, state, receipt_payload, receipt_signature) VALUES (?, ?, ?, ?, ?, ?, ?, ?)",
                        values: [
                            .text(uploadID.uuidString.lowercased()),
                            .text(requestId.uuidString.lowercased()),
                            .text(sha256),
                            .integer(Int64(size)),
                            .text(object.objectID.uuidString.lowercased()),
                            .text(UploadState.durable.rawValue),
                            .text(receipt.payload),
                            .text(receipt.signature)
                        ]
                    )
                    _ = try statement.step()
                }
                return UploadStatus(
                    uploadId: uploadID,
                    sha256: sha256,
                    size: size,
                    chunkSize: vaultChunkSize,
                    received: [],
                    state: .durable,
                    receipt: receipt
                )
            }

            try database.transaction {
                let statement = try database.statement(
                    "INSERT INTO uploads (upload_id, request_id, sha256, size, object_id, state) VALUES (?, ?, ?, ?, ?, ?)",
                    values: [
                        .text(uploadID.uuidString.lowercased()),
                        .text(requestId.uuidString.lowercased()),
                        .text(sha256),
                        .integer(Int64(size)),
                        .text(candidateObjectID.uuidString.lowercased()),
                        .text(UploadState.receiving.rawValue)
                    ]
                )
                _ = try statement.step()
            }
            try ensurePrivateDirectory(stagingDirectory(uploadID)) {
                try self.faultInjector?.hit(.beforeChunkDirectoryParentSync)
            }
            return UploadStatus(
                uploadId: uploadID,
                sha256: sha256,
                size: size,
                chunkSize: vaultChunkSize,
                received: [],
                state: .receiving,
                receipt: nil
            )
        } catch {
            throw mapStorageError(error)
        }
    }

    public func putChunk(uploadID: UUID, index: Int, data: Data) throws -> ChunkAck {
        do {
            let upload = try requiredUpload(uploadID)
            guard index >= 0, index < Self.chunkCount(size: upload.size) else {
                throw StorageError.invalidInput
            }
            let expectedSize = Self.expectedChunkSize(index: index, objectSize: upload.size)
            guard data.count == expectedSize else {
                throw StorageError.integrityFailure
            }
            let digest = hex(Array(SHA256.hash(data: data)))
            let recorded = try chunk(uploadID: uploadID, index: index)

            if let recorded {
                guard recorded.size == expectedSize, recorded.sha256 == digest else {
                    throw StorageError.chunkConflict
                }
                try verifyChunk(uploadID: uploadID, chunk: recorded)
                return ChunkAck(index: index)
            }
            guard upload.state == .receiving else {
                throw upload.state == .failedIntegrity ? StorageError.integrityFailure : StorageError.manifestConflict
            }

            let directory = stagingDirectory(uploadID)
            try ensurePrivateDirectory(directory) {
                try self.faultInjector?.hit(.beforeChunkDirectoryParentSync)
            }
            let destination = chunkURL(uploadID: uploadID, index: index)
            if try pathExists(destination) {
                let orphan = try inspectFile(at: destination)
                if orphan.size == Int64(expectedSize), orphan.sha256 == digest {
                    try synchronizePublishedFileEntry(at: destination) {
                        try self.faultInjector?.hit(.beforeChunkRecoveryDirectorySync)
                    }
                    try recordChunk(uploadID: uploadID, index: index, size: expectedSize, sha256: digest)
                    return ChunkAck(index: index)
                }
                guard unlink(destination.path) == 0 else {
                    throw FileSystemFailure(code: errno)
                }
                try synchronizeDirectory(directory)
            }

            let (temporary, descriptor) = try createTemporaryFile(in: directory, prefix: "chunk-\(index)")
            var descriptorOpen = true
            defer {
                if descriptorOpen { close(descriptor) }
                removeTemporaryFile(temporary)
            }
            try writeAll(data, to: descriptor)
            guard fsync(descriptor) == 0 else {
                throw FileSystemFailure(code: errno)
            }
            guard close(descriptor) == 0 else {
                descriptorOpen = false
                throw FileSystemFailure(code: errno)
            }
            descriptorOpen = false
            try publishNoReplace(
                temporary: temporary,
                destination: destination,
                afterLinkBeforeDirectorySync: {
                    try self.faultInjector?.hit(.afterChunkLinkBeforeDirectorySync)
                }
            )
            try faultInjector?.hit(.afterChunkPublication)
            try recordChunk(uploadID: uploadID, index: index, size: expectedSize, sha256: digest)
            return ChunkAck(index: index)
        } catch {
            throw mapStorageError(error)
        }
    }

    public func status(uploadID: UUID) throws -> UploadStatus {
        do {
            let upload = try requiredUpload(uploadID)
            return try makeStatus(upload)
        } catch {
            throw mapStorageError(error)
        }
    }

    public func commit(uploadID: UUID) throws -> UploadStatus {
        do {
            var upload = try requiredUpload(uploadID)
            if upload.state == .durable {
                try verifyObject(sha256: upload.sha256, size: upload.size)
                guard upload.receipt != nil else {
                    throw StorageError.integrityFailure
                }
                return try makeStatus(upload)
            }
            guard upload.state == .receiving else {
                throw StorageError.integrityFailure
            }

            if let object = try storedObject(sha256: upload.sha256) {
                guard object.size == upload.size else {
                    try markIntegrityFailure(uploadID)
                    throw StorageError.integrityFailure
                }
                do {
                    try verifyObject(sha256: upload.sha256, size: upload.size)
                } catch let error as StorageError where error == .integrityFailure {
                    try markIntegrityFailure(uploadID)
                    throw error
                } catch let error as FileSystemFailure where error.code == ENOENT || error.code == ELOOP {
                    try markIntegrityFailure(uploadID)
                    throw StorageError.integrityFailure
                } catch {
                    throw error
                }
                upload = try finishDurable(upload, objectID: object.objectID)
                return try makeStatus(upload)
            }

            let chunks = try allChunks(uploadID: uploadID)
            guard chunks.count == Self.chunkCount(size: upload.size),
                  chunks.enumerated().allSatisfy({ $0.offset == $0.element.index }) else {
                throw StorageError.missingChunks
            }

            let objectDirectory = objectDirectory(sha256: upload.sha256)
            try ensurePrivateDirectory(objectDirectory) {
                try self.faultInjector?.hit(.beforeObjectDirectoryParentSync)
            }
            let finalURL = objectURL(sha256: upload.sha256)
            let (temporary, descriptor) = try createTemporaryFile(in: objectDirectory, prefix: "assemble")
            var descriptorOpen = true
            defer {
                if descriptorOpen { close(descriptor) }
                removeTemporaryFile(temporary)
            }

            var fullHasher = SHA256()
            var total: Int64 = 0
            do {
                for chunk in chunks {
                    let chunkDigest = try inspectStoredFile(
                        chunkURL(uploadID: uploadID, index: chunk.index),
                        expectedSize: Int64(chunk.size)
                    ) { data in
                        try writeAll(data, to: descriptor)
                        fullHasher.update(data: data)
                        total += Int64(data.count)
                    }
                    guard chunkDigest.sha256 == chunk.sha256 else {
                        throw StorageError.integrityFailure
                    }
                }
            } catch {
                if (error as? StorageError) == .integrityFailure
                    || ((error as? FileSystemFailure).map { $0.code == ENOENT || $0.code == ELOOP } ?? false) {
                    try markIntegrityFailure(uploadID)
                }
                throw error
            }
            let digest = hex(Array(fullHasher.finalize()))
            guard total == Int64(upload.size), digest == upload.sha256 else {
                try markIntegrityFailure(uploadID)
                throw StorageError.integrityFailure
            }
            guard fsync(descriptor) == 0 else {
                throw FileSystemFailure(code: errno)
            }
            guard close(descriptor) == 0 else {
                descriptorOpen = false
                throw FileSystemFailure(code: errno)
            }
            descriptorOpen = false

            if try pathExists(finalURL) {
                let existing = try inspectStoredFile(finalURL, expectedSize: Int64(upload.size))
                guard existing.sha256 == upload.sha256 else {
                    try markIntegrityFailure(uploadID)
                    throw StorageError.integrityFailure
                }
                try synchronizePublishedFileEntry(at: finalURL) {
                    try self.faultInjector?.hit(.beforeObjectRecoveryDirectorySync)
                }
            } else {
                do {
                    try publishNoReplace(
                        temporary: temporary,
                        destination: finalURL,
                        afterLinkBeforeDirectorySync: {
                            try self.faultInjector?.hit(.afterObjectLinkBeforeDirectorySync)
                        }
                    )
                    try faultInjector?.hit(.afterObjectPublication)
                } catch let failure as FileSystemFailure where failure.code == EEXIST {
                    let existing = try inspectStoredFile(finalURL, expectedSize: Int64(upload.size))
                    guard existing.sha256 == upload.sha256 else {
                        try markIntegrityFailure(uploadID)
                        throw StorageError.integrityFailure
                    }
                    try synchronizePublishedFileEntry(at: finalURL) {
                        try self.faultInjector?.hit(.beforeObjectRecoveryDirectorySync)
                    }
                }
            }

            try verifyObject(sha256: upload.sha256, size: upload.size)

            upload = try finishDurable(upload, objectID: upload.objectID)
            return try makeStatus(upload)
        } catch {
            throw mapStorageError(error)
        }
    }

    @discardableResult
    public func export(uploadID: UUID, to destination: URL) throws -> VerifiedExport {
        do {
            guard destination.isFileURL else {
                throw StorageError.invalidInput
            }
            let upload = try requiredUpload(uploadID)
            guard upload.state == .durable else {
                throw StorageError.manifestConflict
            }
            guard Self.isValidDigest(upload.sha256), let recordedObject = try storedObject(sha256: upload.sha256),
                  recordedObject.objectID == upload.objectID, recordedObject.size == upload.size else {
                throw StorageError.integrityFailure
            }
            let parent = destination.standardizedFileURL.deletingLastPathComponent()
            var parentMetadata = stat()
            guard lstat(parent.path, &parentMetadata) == 0,
                  (parentMetadata.st_mode & mode_t(S_IFMT)) == mode_t(S_IFDIR) else {
                throw StorageError.exportFailed
            }
            let object = objectURL(sha256: upload.sha256)
            let (temporary, descriptor) = try createTemporaryFile(in: parent, prefix: ".vault-export")
            var descriptorOpen = true
            defer {
                if descriptorOpen { close(descriptor) }
                removeTemporaryFile(temporary)
            }
            let copied = try inspectStoredFile(object, expectedSize: Int64(upload.size)) { data in
                try writeAll(data, to: descriptor)
            }
            guard copied.sha256 == upload.sha256 else {
                throw StorageError.integrityFailure
            }
            guard fsync(descriptor) == 0 else {
                throw FileSystemFailure(code: errno)
            }
            guard close(descriptor) == 0 else {
                descriptorOpen = false
                throw FileSystemFailure(code: errno)
            }
            descriptorOpen = false
            do {
                try publishNoReplace(temporary: temporary, destination: destination.standardizedFileURL)
            } catch let failure as FileSystemFailure where failure.code == EEXIST {
                throw StorageError.exportFailed
            }
            return VerifiedExport(
                uploadId: upload.uploadID,
                objectId: recordedObject.objectID,
                sha256: copied.sha256,
                size: upload.size
            )
        } catch {
            throw mapStorageError(error)
        }
    }

    private static func configure(_ database: SQLiteDatabase) throws {
        try database.execute("PRAGMA journal_mode=WAL")
        try database.execute("PRAGMA synchronous=FULL")
        try database.execute("PRAGMA foreign_keys=ON")
        try database.execute("PRAGMA trusted_schema=OFF")
        try database.execute("PRAGMA wal_autocheckpoint=1000")
        try database.execute("""
        CREATE TABLE IF NOT EXISTS uploads (
            upload_id TEXT PRIMARY KEY NOT NULL,
            request_id TEXT UNIQUE NOT NULL,
            sha256 TEXT NOT NULL,
            size INTEGER NOT NULL CHECK(size > 0 AND size <= 536870912),
            object_id TEXT NOT NULL,
            state TEXT NOT NULL CHECK(state IN ('RECEIVING', 'DURABLE', 'FAILED_INTEGRITY')),
            receipt_payload TEXT,
            receipt_signature TEXT
        );
        CREATE TABLE IF NOT EXISTS chunks (
            upload_id TEXT NOT NULL REFERENCES uploads(upload_id),
            chunk_index INTEGER NOT NULL CHECK(chunk_index >= 0),
            size INTEGER NOT NULL CHECK(size > 0),
            sha256 TEXT NOT NULL,
            PRIMARY KEY(upload_id, chunk_index)
        );
        CREATE TABLE IF NOT EXISTS objects (
            object_id TEXT PRIMARY KEY NOT NULL,
            sha256 TEXT UNIQUE NOT NULL,
            size INTEGER NOT NULL CHECK(size > 0 AND size <= 536870912)
        );
        """)
    }

    private static func loadOrCreateSigningKey(root: URL) throws -> P256.Signing.PrivateKey {
        let url = root.appendingPathComponent("receipt-key.raw")
        try ensureRegularFileOrMissing(url)
        var metadata = stat()
        if lstat(url.path, &metadata) == 0 {
            let digest = try inspectFile(at: url, expectedSize: 32)
            guard digest.size == 32 else {
                throw StorageError.integrityFailure
            }
            let bytes = try Data(contentsOf: url, options: [.mappedIfSafe])
            do {
                return try P256.Signing.PrivateKey(rawRepresentation: bytes)
            } catch {
                throw StorageError.integrityFailure
            }
        } else if errno != ENOENT {
            throw FileSystemFailure(code: errno)
        }

        let key = P256.Signing.PrivateKey()
        let bytes = key.rawRepresentation
        let temporary = root.appendingPathComponent("receipt-key-\(UUID().uuidString).tmp")
        let descriptor = open(temporary.path, O_CREAT | O_EXCL | O_WRONLY | O_NOFOLLOW, mode_t(0o600))
        guard descriptor >= 0 else {
            throw FileSystemFailure(code: errno)
        }
        var openDescriptor = true
        defer {
            if openDescriptor { close(descriptor) }
            removeTemporaryFile(temporary)
        }
        try writeAll(bytes, to: descriptor)
        guard fsync(descriptor) == 0 else {
            throw FileSystemFailure(code: errno)
        }
        guard close(descriptor) == 0 else {
            openDescriptor = false
            throw FileSystemFailure(code: errno)
        }
        openDescriptor = false
        try publishNoReplace(temporary: temporary, destination: url)
        return key
    }

    private func makeStatus(_ upload: StoredUpload) throws -> UploadStatus {
        let chunks = try allChunks(uploadID: upload.uploadID)
        if upload.state == .durable {
            try verifyObject(sha256: upload.sha256, size: upload.size)
            guard upload.receipt != nil else {
                throw StorageError.integrityFailure
            }
        } else if upload.state == .receiving {
            do {
                for chunk in chunks {
                    try verifyChunk(uploadID: upload.uploadID, chunk: chunk)
                }
            } catch let error as StorageError where error == .integrityFailure {
                try markIntegrityFailure(upload.uploadID)
                return UploadStatus(
                    uploadId: upload.uploadID,
                    sha256: upload.sha256,
                    size: upload.size,
                    chunkSize: vaultChunkSize,
                    received: chunks.map(\.index),
                    state: .failedIntegrity,
                    receipt: nil
                )
            } catch let error as FileSystemFailure where error.code == ENOENT || error.code == ELOOP {
                try markIntegrityFailure(upload.uploadID)
                return UploadStatus(
                    uploadId: upload.uploadID,
                    sha256: upload.sha256,
                    size: upload.size,
                    chunkSize: vaultChunkSize,
                    received: chunks.map(\.index),
                    state: .failedIntegrity,
                    receipt: nil
                )
            }
        }
        return UploadStatus(
            uploadId: upload.uploadID,
            sha256: upload.sha256,
            size: upload.size,
            chunkSize: vaultChunkSize,
            received: chunks.map(\.index),
            state: upload.state,
            receipt: upload.receipt
        )
    }

    private func finishDurable(_ upload: StoredUpload, objectID: UUID) throws -> StoredUpload {
        if upload.state == .durable {
            return upload
        }
        try database.transaction {
            if try storedObject(sha256: upload.sha256) == nil {
                let insert = try database.statement(
                    "INSERT INTO objects (object_id, sha256, size) VALUES (?, ?, ?)",
                    values: [
                        .text(objectID.uuidString.lowercased()),
                        .text(upload.sha256),
                        .integer(Int64(upload.size))
                    ]
                )
                _ = try insert.step()
            }
            let existingObject = try storedObject(sha256: upload.sha256)
            guard let existingObject, existingObject.size == upload.size else {
                throw StorageError.integrityFailure
            }
            let finalReceipt = try makeReceipt(
                uploadID: upload.uploadID,
                objectID: existingObject.objectID,
                sha256: upload.sha256,
                size: upload.size
            )
            let update = try database.statement(
                "UPDATE uploads SET object_id = ?, state = ?, receipt_payload = ?, receipt_signature = ? WHERE upload_id = ? AND state = ?",
                values: [
                    .text(existingObject.objectID.uuidString.lowercased()),
                    .text(UploadState.durable.rawValue),
                    .text(finalReceipt.payload),
                    .text(finalReceipt.signature),
                    .text(upload.uploadID.uuidString.lowercased()),
                    .text(UploadState.receiving.rawValue)
                ]
            )
            _ = try update.step()
        }
        return try requiredUpload(upload.uploadID)
    }

    private func makeReceipt(uploadID: UUID, objectID: UUID, sha256: String, size: Int) throws -> DurableReceipt {
        let payload = ReceiptPayload(
            v: 1,
            ownerId: ownerID,
            uploadId: uploadID,
            objectId: objectID,
            sha256: sha256,
            size: size,
            state: UploadState.durable.rawValue
        )
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            let bytes = try encoder.encode(payload)
            let signature = try signingKey.signature(for: bytes)
            return DurableReceipt(payload: base64URL(bytes), signature: base64URL(signature.rawRepresentation))
        } catch {
            throw StorageError.unavailable
        }
    }

    private func verifyObject(sha256: String, size: Int) throws {
        let url = objectURL(sha256: sha256)
        do {
            let digest = try inspectStoredFile(url, expectedSize: Int64(size))
            guard digest.sha256 == sha256 else {
                throw StorageError.integrityFailure
            }
        } catch let error as FileSystemFailure where error.code == ENOENT || error.code == ELOOP {
            throw StorageError.integrityFailure
        }
    }

    private func verifyChunk(uploadID: UUID, chunk: StoredChunk) throws {
        do {
            let digest = try inspectStoredFile(
                chunkURL(uploadID: uploadID, index: chunk.index),
                expectedSize: Int64(chunk.size)
            )
            guard digest.sha256 == chunk.sha256 else {
                throw StorageError.integrityFailure
            }
        } catch let error as FileSystemFailure where error.code == ENOENT || error.code == ELOOP {
            throw StorageError.integrityFailure
        }
    }

    private func inspectStoredFile(
        _ url: URL,
        expectedSize: Int64,
        consume: ((Data) throws -> Void)? = nil
    ) throws -> FileDigest {
        try inspectFile(at: url, expectedSize: expectedSize, consume: consume)
    }

    private func recordChunk(uploadID: UUID, index: Int, size: Int, sha256: String) throws {
        try database.transaction {
            let statement = try database.statement(
                "INSERT INTO chunks (upload_id, chunk_index, size, sha256) VALUES (?, ?, ?, ?)",
                values: [
                    .text(uploadID.uuidString.lowercased()),
                    .integer(Int64(index)),
                    .integer(Int64(size)),
                    .text(sha256)
                ]
            )
            _ = try statement.step()
        }
    }

    private func markIntegrityFailure(_ uploadID: UUID) throws {
        let statement = try database.statement(
            "UPDATE uploads SET state = ? WHERE upload_id = ? AND state = ?",
            values: [
                .text(UploadState.failedIntegrity.rawValue),
                .text(uploadID.uuidString.lowercased()),
                .text(UploadState.receiving.rawValue)
            ]
        )
        _ = try statement.step()
    }

    private func upload(requestID: UUID) throws -> StoredUpload? {
        let statement = try database.statement(
            "SELECT upload_id, request_id, sha256, size, object_id, state, receipt_payload, receipt_signature FROM uploads WHERE request_id = ?",
            values: [.text(requestID.uuidString.lowercased())]
        )
        guard try statement.step() else { return nil }
        return try decodeUpload(statement)
    }

    private func requiredUpload(_ uploadID: UUID) throws -> StoredUpload {
        let statement = try database.statement(
            "SELECT upload_id, request_id, sha256, size, object_id, state, receipt_payload, receipt_signature FROM uploads WHERE upload_id = ?",
            values: [.text(uploadID.uuidString.lowercased())]
        )
        guard try statement.step() else {
            throw StorageError.uploadNotFound
        }
        return try decodeUpload(statement)
    }

    private func decodeUpload(_ statement: SQLiteStatement) throws -> StoredUpload {
        guard let uploadText = statement.text(at: 0),
              let requestText = statement.text(at: 1),
              let digest = statement.text(at: 2),
              let objectText = statement.text(at: 4),
              let stateText = statement.text(at: 5),
              let uploadID = UUID(uuidString: uploadText),
              let requestID = UUID(uuidString: requestText),
              let objectID = UUID(uuidString: objectText),
              let state = UploadState(rawValue: stateText) else {
            throw StorageError.integrityFailure
        }
        let size64 = statement.integer(at: 3)
        guard size64 > 0, size64 <= Int64(maximumObjectSize) else {
            throw StorageError.integrityFailure
        }
        let payload = statement.text(at: 6)
        let signature = statement.text(at: 7)
        let receipt: DurableReceipt?
        if let payload, let signature {
            receipt = DurableReceipt(payload: payload, signature: signature)
        } else {
            receipt = nil
        }
        return StoredUpload(
            uploadID: uploadID,
            requestID: requestID,
            sha256: digest,
            size: Int(size64),
            objectID: objectID,
            state: state,
            receipt: receipt
        )
    }

    private func chunk(uploadID: UUID, index: Int) throws -> StoredChunk? {
        let statement = try database.statement(
            "SELECT chunk_index, size, sha256 FROM chunks WHERE upload_id = ? AND chunk_index = ?",
            values: [
                .text(uploadID.uuidString.lowercased()),
                .integer(Int64(index))
            ]
        )
        guard try statement.step() else { return nil }
        guard let digest = statement.text(at: 2) else {
            throw StorageError.integrityFailure
        }
        return StoredChunk(index: Int(statement.integer(at: 0)), size: Int(statement.integer(at: 1)), sha256: digest)
    }

    private func allChunks(uploadID: UUID) throws -> [StoredChunk] {
        let statement = try database.statement(
            "SELECT chunk_index, size, sha256 FROM chunks WHERE upload_id = ? ORDER BY chunk_index ASC",
            values: [.text(uploadID.uuidString.lowercased())]
        )
        var chunks: [StoredChunk] = []
        while try statement.step() {
            guard let digest = statement.text(at: 2) else {
                throw StorageError.integrityFailure
            }
            chunks.append(StoredChunk(
                index: Int(statement.integer(at: 0)),
                size: Int(statement.integer(at: 1)),
                sha256: digest
            ))
        }
        return chunks
    }

    private func storedObject(sha256: String) throws -> (objectID: UUID, size: Int)? {
        let statement = try database.statement(
            "SELECT object_id, size FROM objects WHERE sha256 = ?",
            values: [.text(sha256)]
        )
        guard try statement.step() else { return nil }
        guard let objectText = statement.text(at: 0), let objectID = UUID(uuidString: objectText) else {
            throw StorageError.integrityFailure
        }
        return (objectID, Int(statement.integer(at: 1)))
    }

    private func stagingDirectory(_ uploadID: UUID) -> URL {
        root.appendingPathComponent("staging", isDirectory: true)
            .appendingPathComponent(uploadID.uuidString.lowercased(), isDirectory: true)
    }

    private func chunkURL(uploadID: UUID, index: Int) -> URL {
        stagingDirectory(uploadID).appendingPathComponent("\(index).chunk", isDirectory: false)
    }

    private func objectDirectory(sha256: String) -> URL {
        root.appendingPathComponent("objects", isDirectory: true)
            .appendingPathComponent(String(sha256.prefix(2)), isDirectory: true)
    }

    private func objectURL(sha256: String) -> URL {
        objectDirectory(sha256: sha256).appendingPathComponent(sha256, isDirectory: false)
    }

    private func pathExists(_ url: URL) throws -> Bool {
        var metadata = stat()
        if lstat(url.path, &metadata) == 0 {
            return true
        }
        if errno == ENOENT {
            return false
        }
        throw FileSystemFailure(code: errno)
    }

    private static func chunkCount(size: Int) -> Int {
        (size + vaultChunkSize - 1) / vaultChunkSize
    }

    private static func expectedChunkSize(index: Int, objectSize: Int) -> Int {
        min(vaultChunkSize, objectSize - index * vaultChunkSize)
    }

    private static func isValidDigest(_ digest: String) -> Bool {
        digest.utf8.count == 64 && digest.utf8.allSatisfy {
            ($0 >= 48 && $0 <= 57) || ($0 >= 97 && $0 <= 102)
        }
    }
}
