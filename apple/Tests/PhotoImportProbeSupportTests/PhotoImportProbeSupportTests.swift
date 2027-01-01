import CryptoKit
import Darwin
import Foundation
import XCTest

final class PhotoImportProbeSupportTests: XCTestCase {
    func testLoadsOnlyPinnedPNGBytes() throws {
        let bytes = try VerifiedProbePNG.load(from: fixtureURL())
        XCTAssertEqual(bytes.count, VerifiedProbePNG.expectedByteCount)
        XCTAssertEqual(sha256(bytes), VerifiedProbePNG.expectedSHA256)
    }

    func testFixtureReaderRejectsWrongLengthDigestAndNonRegularFiles() throws {
        let directory = try makeTemporaryDirectory()
        let wrongDigest = directory.appendingPathComponent("wrong-digest.png")
        try Data(repeating: 0x41, count: VerifiedProbePNG.expectedByteCount).write(to: wrongDigest)
        XCTAssertThrowsError(try VerifiedProbePNG.load(from: wrongDigest)) {
            XCTAssertEqual($0 as? ProbeSupportError, .invalidFixture)
        }

        let tooShort = directory.appendingPathComponent("too-short.png")
        try Data(repeating: 0x42, count: VerifiedProbePNG.expectedByteCount - 1).write(to: tooShort)
        XCTAssertThrowsError(try VerifiedProbePNG.load(from: tooShort)) {
            XCTAssertEqual($0 as? ProbeSupportError, .invalidFixture)
        }

        let tooLarge = directory.appendingPathComponent("too-large.png")
        try Data(repeating: 0x43, count: VerifiedProbePNG.expectedByteCount + 1).write(to: tooLarge)
        XCTAssertThrowsError(try VerifiedProbePNG.load(from: tooLarge)) {
            XCTAssertEqual($0 as? ProbeSupportError, .invalidFixture)
        }

        XCTAssertThrowsError(try VerifiedProbePNG.load(from: directory)) {
            XCTAssertEqual($0 as? ProbeSupportError, .invalidFixture)
        }

        let fifo = directory.appendingPathComponent("pipe.png")
        XCTAssertEqual(fifo.path.withCString { path in
            mkfifo(path, mode_t(0o600))
        }, 0)
        XCTAssertThrowsError(try VerifiedProbePNG.load(from: fifo)) {
            XCTAssertEqual($0 as? ProbeSupportError, .invalidFixture)
        }

        let symlink = directory.appendingPathComponent("linked.png")
        XCTAssertEqual(symlink.path.withCString { source in
            fixtureURL().path.withCString { target in
                Darwin.symlink(target, source)
            }
        }, 0)
        XCTAssertThrowsError(try VerifiedProbePNG.load(from: symlink)) {
            XCTAssertEqual($0 as? ProbeSupportError, .unavailable)
        }
    }

    func testConcurrentReservationsHaveOneWinnerAndSurviveReload() async throws {
        let directory = try makeJournalDirectory()
        let outcomes = await withTaskGroup(of: Result<ProbeReserveResult, ProbeSupportError>.self) { group in
            for _ in 0..<24 {
                group.addTask {
                    do {
                        return .success(try ProbeJournal(directory: directory).reserve())
                    } catch let error as ProbeSupportError {
                        return .failure(error)
                    } catch {
                        return .failure(.unavailable)
                    }
                }
            }
            var results: [Result<ProbeReserveResult, ProbeSupportError>] = []
            for await result in group {
                results.append(result)
            }
            return results
        }

        XCTAssertTrue(outcomes.allSatisfy {
            if case .success = $0 { return true }
            return false
        })
        let reservations = outcomes.compactMap { outcome -> ProbeReservation? in
            guard case .success(.reserved(let reservation)) = outcome else { return nil }
            return reservation
        }
        XCTAssertEqual(reservations.count, 1)
        XCTAssertEqual(outcomes.filter { $0 == .success(.pending) }.count, 23)

        let reloaded = try ProbeJournal(directory: directory)
        XCTAssertEqual(try reloaded.state(), .pending)
        XCTAssertEqual(try reloaded.reserve(), .pending)
    }

    func testImportedMarkerRequiresMatchingReservationAndReadsBackDurably() throws {
        let directory = try makeJournalDirectory()
        let otherDirectory = try makeJournalDirectory()
        let journal = try ProbeJournal(directory: directory)
        let otherJournal = try ProbeJournal(directory: otherDirectory)
        XCTAssertEqual(try journal.state(), .available)

        guard case .reserved(let foreignReservation) = try otherJournal.reserve() else {
            return XCTFail("The separate journal should issue its own reservation")
        }
        XCTAssertThrowsError(try journal.markImported(reservation: foreignReservation)) {
            XCTAssertEqual($0 as? ProbeSupportError, .invalidReservation)
        }
        XCTAssertEqual(try journal.state(), .available)

        guard case .reserved(let reservation) = try journal.reserve() else {
            return XCTFail("The available journal should issue one reservation")
        }
        XCTAssertEqual(try journal.state(), .pending)
        try journal.markImported(reservation: reservation)
        XCTAssertEqual(try ProbeJournal(directory: directory).state(), .imported)
        try ProbeJournal(directory: directory).markImported(reservation: reservation)
    }

    func testCorruptOrInconsistentJournalFailsClosed() throws {
        let directory = try makeJournalDirectory()
        let journal = try ProbeJournal(directory: directory)
        let pending = directory.appendingPathComponent("photo-import-probe.pending")
        try Data("not-a-reservation".utf8).write(to: pending)
        XCTAssertThrowsError(try journal.state()) {
            XCTAssertEqual($0 as? ProbeSupportError, .corruptJournal)
        }

        let otherDirectory = try makeJournalDirectory()
        let inconsistent = try ProbeJournal(directory: otherDirectory)
        let imported = otherDirectory.appendingPathComponent("photo-import-probe.imported")
        try Data("home-photo-vault-probe-v1:00000000-0000-0000-0000-000000000000\n".utf8)
            .write(to: imported)
        XCTAssertThrowsError(try inconsistent.state()) {
            XCTAssertEqual($0 as? ProbeSupportError, .corruptJournal)
        }
    }

    private func fixtureURL() -> URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("test/fixtures/photo-import-probe.png")
    }

    private func makeTemporaryDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("photo-import-probe-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: directory)
        }
        return directory
    }

    private func makeJournalDirectory() throws -> URL {
        let parent = try makeTemporaryDirectory()
        return parent.appendingPathComponent("journal", isDirectory: true)
    }

    private func sha256(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}
