import CryptoKit
import Foundation
import XCTest
@testable import VaultStorage

final class VaultStorageTests: XCTestCase {
    func testCommitSignsReceiptAndExportsExactOriginalWithoutReplacement() async throws {
        let root = try makeRoot()
        let store = try VaultStore(root: root)
        let bytes = Data("synthetic-original-bytes\0with-trailing-data".utf8)
        let digest = sha256(bytes)
        let requestID = UUID()

        let created = try await store.create(requestId: requestID, sha256: digest, size: bytes.count)
        XCTAssertEqual(created.state, .receiving)
        XCTAssertEqual(created.chunkSize, 4 * 1_024 * 1_024)
        let ack = try await store.putChunk(uploadID: created.uploadId, index: 0, data: bytes)
        XCTAssertEqual(ack, ChunkAck(index: 0))

        let durable = try await store.commit(uploadID: created.uploadId)
        XCTAssertEqual(durable.state, .durable)
        XCTAssertEqual(durable.received, [0])
        guard let receipt = durable.receipt else {
            return XCTFail("A durable upload must include its stored receipt")
        }
        let repeatedCommit = try await store.commit(uploadID: created.uploadId)
        XCTAssertEqual(repeatedCommit, durable)

        let session = await store.session()
        XCTAssertEqual(session.ownerId, "local-fixture")
        let payload = try XCTUnwrap(decodeBase64URL(receipt.payload))
        let signatureBytes = try XCTUnwrap(decodeBase64URL(receipt.signature))
        let publicKeyBytes = try XCTUnwrap(decodeBase64URL(session.publicKey))
        XCTAssertEqual(signatureBytes.count, 64)
        let publicKey = try P256.Signing.PublicKey(x963Representation: publicKeyBytes)
        let signature = try P256.Signing.ECDSASignature(rawRepresentation: signatureBytes)
        XCTAssertTrue(publicKey.isValidSignature(signature, for: payload))

        let decoded = try XCTUnwrap(JSONSerialization.jsonObject(with: payload) as? [String: Any])
        XCTAssertEqual(decoded["v"] as? Int, 1)
        XCTAssertEqual(decoded["ownerId"] as? String, "local-fixture")
        XCTAssertEqual(decoded["uploadId"] as? String, created.uploadId.uuidString)
        XCTAssertEqual(decoded["sha256"] as? String, digest)
        XCTAssertEqual(decoded["size"] as? Int, bytes.count)
        XCTAssertEqual(decoded["state"] as? String, "DURABLE")

        let destination = root.deletingLastPathComponent().appendingPathComponent("export-\(UUID().uuidString).bin")
        try await store.export(uploadID: created.uploadId, to: destination)
        XCTAssertEqual(try Data(contentsOf: destination), bytes)
        await assertStorageError(.exportFailed) {
            try await store.export(uploadID: created.uploadId, to: destination)
        }
    }

    func testRestartResumesOnlyRecordedChunksAndRequestIdempotency() async throws {
        let root = try makeRoot()
        let first = Data(repeating: 0x31, count: 4 * 1_024 * 1_024)
        let last = Data([0x41, 0x42, 0x43, 0x44, 0x45])
        let allBytes = first + last
        let digest = sha256(allBytes)
        let requestID = UUID()
        var store: VaultStore? = try VaultStore(root: root)
        let originalPublicKey = await store!.session().publicKey
        let created = try await store!.create(requestId: requestID, sha256: digest, size: allBytes.count)
        _ = try await store!.putChunk(uploadID: created.uploadId, index: 0, data: first)
        store = nil

        store = try VaultStore(root: root)
        let resumedPublicKey = await store!.session().publicKey
        XCTAssertEqual(resumedPublicKey, originalPublicKey)
        let resumed = try await store!.status(uploadID: created.uploadId)
        XCTAssertEqual(resumed.received, [0])
        XCTAssertEqual(resumed.state, .receiving)
        let sameRequest = try await store!.create(requestId: requestID, sha256: digest, size: allBytes.count)
        XCTAssertEqual(sameRequest.uploadId, created.uploadId)
        _ = try await store!.putChunk(uploadID: created.uploadId, index: 1, data: last)
        let durable = try await store!.commit(uploadID: created.uploadId)
        XCTAssertEqual(durable.state, .durable)
        XCTAssertEqual(durable.received, [0, 1])
    }

    func testManifestAndChunkConflictsDoNotReplaceAcceptedBytes() async throws {
        let root = try makeRoot()
        let store = try VaultStore(root: root)
        let accepted = Data("original".utf8)
        let changed = Data("modified".utf8)
        XCTAssertEqual(accepted.count, changed.count)
        let requestID = UUID()
        let created = try await store.create(
            requestId: requestID,
            sha256: sha256(accepted),
            size: accepted.count
        )

        await assertStorageError(.manifestConflict) {
            _ = try await store.create(
                requestId: requestID,
                sha256: sha256(changed),
                size: changed.count
            )
        }
        _ = try await store.putChunk(uploadID: created.uploadId, index: 0, data: accepted)
        await assertStorageError(.chunkConflict) {
            _ = try await store.putChunk(uploadID: created.uploadId, index: 0, data: changed)
        }
        let status = try await store.status(uploadID: created.uploadId)
        XCTAssertEqual(status.received, [0])
        let durable = try await store.commit(uploadID: created.uploadId)
        XCTAssertEqual(durable.state, .durable)
        let export = root.deletingLastPathComponent().appendingPathComponent("kept-\(UUID().uuidString).bin")
        try await store.export(uploadID: created.uploadId, to: export)
        XCTAssertEqual(try Data(contentsOf: export), accepted)
    }

    func testSeparateObservationsDeduplicateOnlyVerifiedIdenticalBytes() async throws {
        let root = try makeRoot()
        let store = try VaultStore(root: root)
        let original = Data("source-one".utf8)
        let changed = Data("source-two".utf8)
        XCTAssertEqual(original.count, changed.count)

        let first = try await store.create(requestId: UUID(), sha256: sha256(original), size: original.count)
        _ = try await store.putChunk(uploadID: first.uploadId, index: 0, data: original)
        let firstDurable = try await store.commit(uploadID: first.uploadId)

        let unchangedObservation = try await store.create(
            requestId: UUID(),
            sha256: sha256(original),
            size: original.count
        )
        XCTAssertNotEqual(unchangedObservation.uploadId, first.uploadId)
        XCTAssertEqual(unchangedObservation.state, .durable)
        XCTAssertEqual(objectID(from: unchangedObservation.receipt), objectID(from: firstDurable.receipt))

        let changedObservation = try await store.create(
            requestId: UUID(),
            sha256: sha256(changed),
            size: changed.count
        )
        XCTAssertEqual(changedObservation.state, .receiving)
        _ = try await store.putChunk(uploadID: changedObservation.uploadId, index: 0, data: changed)
        let changedDurable = try await store.commit(uploadID: changedObservation.uploadId)
        XCTAssertNotEqual(objectID(from: changedDurable.receipt), objectID(from: firstDurable.receipt))
    }

    func testLostChunkAndObjectAcknowledgementsRecoverAfterRestart() async throws {
        let root = try makeRoot()
        let bytes = Data("synthetic-restart-recovery".utf8)
        let digest = sha256(bytes)
        let injector = StorageFaultInjector(failingOnceAt: [.afterChunkPublication])
        var store: VaultStore? = try VaultStore(root: root, faultInjector: injector)
        let created = try await store!.create(requestId: UUID(), sha256: digest, size: bytes.count)
        await assertStorageError(.unavailable) {
            _ = try await store!.putChunk(uploadID: created.uploadId, index: 0, data: bytes)
        }
        let afterLostAck = try await store!.status(uploadID: created.uploadId)
        XCTAssertEqual(afterLostAck.received, [])
        _ = try await store!.putChunk(uploadID: created.uploadId, index: 0, data: bytes)
        store = nil

        let objectFaults = StorageFaultInjector(failingOnceAt: [.afterObjectPublication])
        store = try VaultStore(root: root, faultInjector: objectFaults)
        await assertStorageError(.unavailable) {
            _ = try await store!.commit(uploadID: created.uploadId)
        }
        store = nil

        store = try VaultStore(root: root)
        let recovered = try await store!.commit(uploadID: created.uploadId)
        XCTAssertEqual(recovered.state, .durable)
        XCTAssertNotNil(recovered.receipt)
        let repeated = try await store!.commit(uploadID: created.uploadId)
        XCTAssertEqual(repeated.receipt, recovered.receipt)
    }

    func testParentDirectorySyncFailureBlocksResponsesAndRetrySyncsExistingEntries() async throws {
        let root = try makeRoot()
        let bytes = Data("synthetic-parent-sync".utf8)
        let requestID = UUID()
        let injector = StorageFaultInjector(failingOnceAt: [
            .beforeChunkDirectoryParentSync,
            .beforeObjectDirectoryParentSync
        ])
        let store = try VaultStore(root: root, faultInjector: injector)

        await assertStorageError(.unavailable) {
            _ = try await store.create(requestId: requestID, sha256: sha256(bytes), size: bytes.count)
        }
        let resumed = try await store.create(requestId: requestID, sha256: sha256(bytes), size: bytes.count)
        XCTAssertEqual(resumed.state, .receiving)
        _ = try await store.putChunk(uploadID: resumed.uploadId, index: 0, data: bytes)

        await assertStorageError(.unavailable) {
            _ = try await store.commit(uploadID: resumed.uploadId)
        }
        let durable = try await store.commit(uploadID: resumed.uploadId)
        XCTAssertEqual(durable.state, .durable)
        XCTAssertNotNil(durable.receipt)
    }

    func testRecoveredChunkAndObjectLinksSyncBeforeAcknowledgementOrReceipt() async throws {
        let root = try makeRoot()
        let bytes = Data("synthetic-publication-window".utf8)
        let digest = sha256(bytes)
        let injector = StorageFaultInjector(failingOnceAt: [
            .afterChunkLinkBeforeDirectorySync,
            .beforeChunkRecoveryDirectorySync,
            .afterObjectLinkBeforeDirectorySync,
            .beforeObjectRecoveryDirectorySync
        ])
        var store: VaultStore? = try VaultStore(root: root, faultInjector: injector)
        let created = try await store!.create(requestId: UUID(), sha256: digest, size: bytes.count)

        await assertStorageError(.unavailable) {
            _ = try await store!.putChunk(uploadID: created.uploadId, index: 0, data: bytes)
        }
        store = nil
        store = try VaultStore(root: root, faultInjector: injector)
        await assertStorageError(.unavailable) {
            _ = try await store!.putChunk(uploadID: created.uploadId, index: 0, data: bytes)
        }
        let unacknowledged = try await store!.status(uploadID: created.uploadId)
        XCTAssertEqual(unacknowledged.received, [])
        _ = try await store!.putChunk(uploadID: created.uploadId, index: 0, data: bytes)
        store = nil

        store = try VaultStore(root: root, faultInjector: injector)
        await assertStorageError(.unavailable) {
            _ = try await store!.commit(uploadID: created.uploadId)
        }
        store = nil
        store = try VaultStore(root: root, faultInjector: injector)
        await assertStorageError(.unavailable) {
            _ = try await store!.commit(uploadID: created.uploadId)
        }
        let uncommitted = try await store!.status(uploadID: created.uploadId)
        XCTAssertEqual(uncommitted.state, .receiving)
        XCTAssertNil(uncommitted.receipt)
        let durable = try await store!.commit(uploadID: created.uploadId)
        XCTAssertEqual(durable.state, .durable)
        XCTAssertNotNil(durable.receipt)
    }

    func testMissingChunksStayUnverifiedAndCorruptCommittedObjectsAreErrors() async throws {
        let root = try makeRoot()
        let store = try VaultStore(root: root)
        let bytes = Data("synthetic integrity check".utf8)
        let created = try await store.create(requestId: UUID(), sha256: sha256(bytes), size: bytes.count)
        await assertStorageError(.missingChunks) {
            _ = try await store.commit(uploadID: created.uploadId)
        }
        let incomplete = try await store.status(uploadID: created.uploadId)
        XCTAssertEqual(incomplete.state, .receiving)
        _ = try await store.putChunk(uploadID: created.uploadId, index: 0, data: bytes)
        let durable = try await store.commit(uploadID: created.uploadId)
        XCTAssertEqual(durable.state, .durable)

        let object = root.appendingPathComponent("objects", isDirectory: true)
            .appendingPathComponent(String(created.sha256.prefix(2)), isDirectory: true)
            .appendingPathComponent(created.sha256)
        try Data("changed".utf8).write(to: object, options: .atomic)
        await assertStorageError(.integrityFailure) {
            _ = try await store.status(uploadID: created.uploadId)
        }
        await assertStorageError(.integrityFailure) {
            try await store.export(uploadID: created.uploadId, to: root.appendingPathComponent("corrupt-export.bin"))
        }
    }

    func testWriterLockRejectsSecondProcessOwnerAndInputLimitsAreChecked() async throws {
        let root = try makeRoot()
        let store = try VaultStore(root: root)
        XCTAssertThrowsError(try VaultStore(root: root)) { error in
            XCTAssertEqual(error as? StorageError, .lockUnavailable)
        }
        await assertStorageError(.invalidInput) {
            _ = try await store.create(requestId: UUID(), sha256: String(repeating: "A", count: 64), size: 1)
        }
        await assertStorageError(.invalidInput) {
            _ = try await store.create(requestId: UUID(), sha256: String(repeating: "0", count: 64), size: 0)
        }
    }

    func testExportRejectsUploadWithInconsistentObjectIdentity() async throws {
        let root = try makeRoot()
        let store = try VaultStore(root: root)
        let bytes = Data("synthetic export identity".utf8)
        let upload = try await store.create(requestId: UUID(), sha256: sha256(bytes), size: bytes.count)
        _ = try await store.putChunk(uploadID: upload.uploadId, index: 0, data: bytes)
        _ = try await store.commit(uploadID: upload.uploadId)

        let database = try SQLiteDatabase(url: root.appendingPathComponent("vault.sqlite3"))
        let tamper = try database.statement(
            "UPDATE uploads SET object_id = ? WHERE upload_id = ?",
            values: [.text(UUID().uuidString.lowercased()), .text(upload.uploadId.uuidString.lowercased())]
        )
        _ = try tamper.step()

        let destination = root.appendingPathComponent("inconsistent-export.bin")
        await assertStorageError(.integrityFailure) {
            try await store.export(uploadID: upload.uploadId, to: destination)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
    }

    private func makeRoot() throws -> URL {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("vault-storage-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: base)
        }
        return base.appendingPathComponent("vault", isDirectory: true)
    }

    private func objectID(from receipt: DurableReceipt?) -> String? {
        guard let receipt, let payload = decodeBase64URL(receipt.payload),
              let decoded = try? JSONSerialization.jsonObject(with: payload) as? [String: Any] else {
            return nil
        }
        return decoded["objectId"] as? String
    }

    private func sha256(_ data: Data) -> String {
        hex(Array(SHA256.hash(data: data)))
    }

    private func decodeBase64URL(_ value: String) -> Data? {
        var encoded = value.replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        let padding = (4 - encoded.count % 4) % 4
        encoded += String(repeating: "=", count: padding)
        return Data(base64Encoded: encoded)
    }

    private func assertStorageError(
        _ expected: StorageError,
        file: StaticString = #filePath,
        line: UInt = #line,
        operation: () async throws -> Void
    ) async {
        do {
            try await operation()
            XCTFail("Expected storage error \(expected)", file: file, line: line)
        } catch {
            XCTAssertEqual(error as? StorageError, expected, file: file, line: line)
        }
    }
}
