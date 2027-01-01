import CryptoKit
import Darwin
import Foundation
import XCTest

final class VerifiedVaultExportTests: XCTestCase {
    func testParsesExactReceiverMetadata() throws {
        let bytes = Data((0..<173_219).map { UInt8(($0 * 31) % 251) })
        let value = try export(for: bytes)
        XCTAssertEqual(value.size, bytes.count)
        XCTAssertEqual(value.sha256, sha256(bytes))
    }

    func testRejectsMalformedMetadataAndOutOfRangeSizes() throws {
        let digest = String(repeating: "a", count: 64)
        let base = #"{"uploadId":"11111111-1111-4111-8111-111111111111","objectId":"22222222-2222-4222-8222-222222222222","sha256":"\#(digest)","size":1}"#
        let invalid = [
            base.replacingOccurrences(of: digest, with: String(repeating: "A", count: 64)),
            base.replacingOccurrences(of: #""size":1"#, with: #""size":0"#),
            base.replacingOccurrences(of: #""size":1"#, with: #""size":536870913"#),
            base.replacingOccurrences(of: #""size":1"#, with: #""size":1.5"#),
            base.replacingOccurrences(of: #""size":1"#, with: #""size":true"#),
            base.replacingOccurrences(of: #""size":1"#, with: #""size":1,"extra":0"#),
            #"{"uploadId":"nope","objectId":"22222222-2222-4222-8222-222222222222","sha256":"\#(digest)","size":1}"#
        ]
        for manifest in invalid {
            XCTAssertThrowsError(try VerifiedVaultExport.parse(manifest)) {
                XCTAssertEqual($0 as? VaultExportError, .invalidMetadata)
            }
        }
    }

    func testStageStreamsAndReturnsVerifiedPrivateChildDirectory() throws {
        let bytes = Data((0..<2_000_003).map { UInt8(($0 * 17) % 253) })
        let value = try export(for: bytes)
        let parent = try makeDirectory()
        let sourceURL = parent.appendingPathComponent("generated-source")
        try bytes.write(to: sourceURL)
        let source = try FileHandle(forReadingFrom: sourceURL)
        defer { try? source.close() }

        let staged = try value.stage(source: source, in: parent)
        XCTAssertEqual(staged.directory.deletingLastPathComponent(), parent)
        XCTAssertNotEqual(staged.directory, parent)
        XCTAssertEqual(try Data(contentsOf: staged.url), bytes)
        XCTAssertEqual(sha256(try Data(contentsOf: staged.url)), value.sha256)

        var info = stat()
        XCTAssertEqual(staged.url.path.withCString { lstat($0, &info) }, 0)
        XCTAssertEqual(info.st_mode & mode_t(0o777), mode_t(0o600))
        XCTAssertEqual(staged.directory.path.withCString { lstat($0, &info) }, 0)
        XCTAssertEqual(info.st_mode & mode_t(0o777), mode_t(0o700))
    }

    func testStageRejectsShortTrailingAndDigestMismatchAndCleansOwnedChild() throws {
        let bytes = Data((0..<131_071).map { UInt8(($0 * 7) % 239) })
        let parent = try makeDirectory()
        let valid = try export(for: bytes)

        let short = try sourceFile(bytes.dropLast(), in: parent)
        XCTAssertThrowsError(try valid.stage(source: short, in: parent)) {
            XCTAssertEqual($0 as? VaultExportError, .invalidContent)
        }
        try short.close()

        let trailing = try sourceFile(bytes + Data([0x42]), in: parent)
        XCTAssertThrowsError(try valid.stage(source: trailing, in: parent)) {
            XCTAssertEqual($0 as? VaultExportError, .invalidContent)
        }
        try trailing.close()

        let wrongDigest = try VerifiedVaultExport.parse(manifest(
            uploadID: UUID(), objectID: UUID(), digest: String(repeating: "0", count: 64), size: bytes.count
        ))
        let mismatched = try sourceFile(bytes, in: parent)
        XCTAssertThrowsError(try wrongDigest.stage(source: mismatched, in: parent)) {
            XCTAssertEqual($0 as? VaultExportError, .invalidContent)
        }
        try mismatched.close()

        let stagedChildren = try FileManager.default.contentsOfDirectory(atPath: parent.path)
            .filter { $0.hasPrefix(".vault-export-") }
        XCTAssertTrue(stagedChildren.isEmpty)
    }

    func testVerifyChecksExactSourceWithoutCreatingStagingFiles() throws {
        let bytes = Data((0..<600_013).map { UInt8(($0 * 19) % 241) })
        let parent = try makeDirectory()
        let source = try sourceFile(bytes, in: parent)
        defer { try? source.close() }
        try export(for: bytes).verify(source: source)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: parent.path).count, 1)
    }

    func testExportJournalDeduplicatesObjectAcrossUploadIDsAndRejectsManifestMismatch() throws {
        let bytes = Data((0..<97_321).map { UInt8(($0 * 13) % 233) })
        let first = try export(for: bytes)
        let repeatedUpload = try VerifiedVaultExport.parse(manifest(
            uploadID: UUID(), objectID: first.objectID, digest: first.sha256, size: first.size
        ))
        let changedContentClaim = try VerifiedVaultExport.parse(manifest(
            uploadID: UUID(), objectID: first.objectID, digest: String(repeating: "0", count: 64), size: first.size
        ))
        let journal = try ProbeRunJournal(root: makeDirectory())

        try importExport(first, using: journal)
        XCTAssertEqual(try journal.acquire(export: repeatedUpload), .alreadyImported)
        XCTAssertThrowsError(try journal.acquire(export: changedContentClaim)) {
            XCTAssertEqual($0 as? ProbeSupportError, .corruptJournal)
        }
    }

    func testExportAndLegacyRunUUIDCollisionsFailClosed() throws {
        let bytes = Data((0..<4097).map { UInt8(($0 * 23) % 251) })

        let legacyRoot = try makeDirectory()
        let legacyJournal = try ProbeRunJournal(root: legacyRoot)
        let legacyID = UUID()
        try importLegacyRun(legacyID, using: legacyJournal)
        let collidingExport = try VerifiedVaultExport.parse(manifest(
            uploadID: UUID(), objectID: legacyID, digest: sha256(bytes), size: bytes.count
        ))
        XCTAssertThrowsError(try legacyJournal.acquire(export: collidingExport)) {
            XCTAssertEqual($0 as? ProbeSupportError, .corruptJournal)
        }

        let exportRoot = try makeDirectory()
        let exportJournal = try ProbeRunJournal(root: exportRoot)
        let boundExport = try export(for: bytes)
        try importExport(boundExport, using: exportJournal)
        XCTAssertThrowsError(try exportJournal.acquire(requestID: boundExport.objectID)) {
            XCTAssertEqual($0 as? ProbeSupportError, .corruptJournal)
        }
    }

    private func export(for bytes: Data) throws -> VerifiedVaultExport {
        try VerifiedVaultExport.parse(manifest(uploadID: UUID(), objectID: UUID(), digest: sha256(bytes), size: bytes.count))
    }

    private func manifest(uploadID: UUID, objectID: UUID, digest: String, size: Int) -> String {
        #"{"uploadId":"\#(uploadID.uuidString.lowercased())","objectId":"\#(objectID.uuidString.lowercased())","sha256":"\#(digest)","size":\#(size)}"#
    }

    private func sha256(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private func sourceFile(_ bytes: Data, in directory: URL) throws -> FileHandle {
        let url = directory.appendingPathComponent(UUID().uuidString)
        try Data(bytes).write(to: url)
        return try FileHandle(forReadingFrom: url)
    }

    private func importExport(_ export: VerifiedVaultExport, using journal: ProbeRunJournal) throws {
        guard case .acquired(let reservation) = try journal.acquire(export: export) else {
            throw ProbeSupportError.unavailable
        }
        try reservation.markImported()
    }

    private func importLegacyRun(_ requestID: UUID, using journal: ProbeRunJournal) throws {
        guard case .acquired(let reservation) = try journal.acquire(requestID: requestID) else {
            throw ProbeSupportError.unavailable
        }
        try reservation.markImported()
    }

    private func makeDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("verified-vault-export-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        return directory
    }
}
