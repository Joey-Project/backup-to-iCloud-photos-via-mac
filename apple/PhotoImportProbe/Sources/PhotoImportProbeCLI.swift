import AppKit
import CoreGraphics
import Darwin
import Foundation

@MainActor
enum PhotoImportProbeCLI {
    private static let accountName = "photovault-test"
    private static let exitUsage: Int32 = 64
    private static let exitInvalidFixture: Int32 = 65
    private static let exitIO: Int32 = 74
    private static let exitPolicy: Int32 = 77
    private static let exitUnresolved: Int32 = 75

    private enum Command {
        case verifyFixture
        case importFixture(UUID)
        case verifyExport(String)
        case importExport(String)
        case authorizePhotos
        case invalid
    }

    static func run(arguments: [String]) async -> Int32 {
        let command = parse(arguments)
        switch command {
        case .verifyFixture:
            return verifyFixture()
        case .importFixture(let runID):
            return await importFixture(runID: runID)
        case .verifyExport(let manifest):
            return verifyExport(manifestJSON: manifest)
        case .importExport(let manifest):
            return await importExport(manifestJSON: manifest)
        case .authorizePhotos:
            return await authorizePhotos()
        case .invalid:
            return emit(
                ["command": "invalid", "error": "invalid_arguments", "status": "ERROR"],
                exitCode: exitUsage
            )
        }
    }

    private static func parse(_ arguments: [String]) -> Command {
        guard let first = arguments.first else { return .invalid }
        switch first {
        case "--verify-fixture" where arguments.count == 1:
            return .verifyFixture
        case "--authorize-photos" where arguments.count == 1:
            return .authorizePhotos
        case "--verify-export" where arguments.count == 2:
            return .verifyExport(arguments[1])
        case "--import-export" where arguments.count == 2:
            return .importExport(arguments[1])
        case "--import-fixture" where arguments.count == 2:
            guard let runID = UUID(uuidString: arguments[1]),
                  runID.uuidString.caseInsensitiveCompare(arguments[1]) == .orderedSame else {
                return .invalid
            }
            return .importFixture(runID)
        default:
            return .invalid
        }
    }

    private static func verifyExport(manifestJSON: String) -> Int32 {
        do {
            let manifest = try VerifiedVaultExport.parse(manifestJSON)
            try manifest.verify(source: .standardInput)
            return exportResult(command: "verify-export", manifest: manifest, status: "VERIFIED", exitCode: 0)
        } catch VaultExportError.invalidMetadata {
            return exportError(command: "verify-export", error: "invalid_manifest", exitCode: exitInvalidFixture)
        } catch VaultExportError.invalidContent {
            return exportError(command: "verify-export", error: "export_mismatch", exitCode: exitInvalidFixture)
        } catch {
            return exportError(command: "verify-export", error: "input_unavailable", exitCode: exitIO)
        }
    }

    private static func importExport(manifestJSON: String) async -> Int32 {
        guard isAuthorizedTestAccount() else {
            return exportError(command: "import-export", error: "account_mismatch", exitCode: exitPolicy)
        }
        guard !ProbePhotoLibrary.hasReadWriteAuthorization else {
            return exportError(command: "import-export", error: "read_write_access_granted", exitCode: exitPolicy)
        }
        guard ProbePhotoLibrary.addOnlyAuthorizationStatus() == .authorized else {
            return exportError(command: "import-export", error: "add_only_access_not_granted", exitCode: exitPolicy)
        }

        let manifest: VerifiedVaultExport
        do {
            manifest = try VerifiedVaultExport.parse(manifestJSON)
        } catch {
            return exportError(command: "import-export", error: "invalid_manifest", exitCode: exitInvalidFixture)
        }

        let staged: StagedVaultOriginal
        do {
            staged = try manifest.stage(source: .standardInput, in: FileManager.default.temporaryDirectory)
        } catch VaultExportError.invalidContent {
            return exportError(command: "import-export", error: "export_mismatch", exitCode: exitInvalidFixture)
        } catch {
            return exportError(command: "import-export", error: "input_unavailable", exitCode: exitIO)
        }
        defer { try? FileManager.default.removeItem(at: staged.directory) }

        let media: VaultOriginalMedia
        do {
            media = try await ProbePhotoLibrary.identifyVaultOriginal(at: staged.url)
        } catch VaultOriginalMediaError.unsupported {
            return exportError(command: "import-export", error: "unsupported_media", exitCode: exitInvalidFixture, manifest: manifest)
        } catch {
            return exportError(command: "import-export", error: "media_unreadable", exitCode: exitIO, manifest: manifest)
        }

        do {
            let journal = try ProbeRunJournal(root: journalDirectory())
            switch try journal.acquire(export: manifest) {
            case .alreadyImported:
                return exportResult(command: "import-export", manifest: manifest, status: "IMPORTED", exitCode: 0)
            case .pending:
                return exportError(command: "import-export", error: "run_unresolved", exitCode: exitUnresolved, manifest: manifest)
            case .acquired(let reservation):
                let succeeded = await ProbePhotoLibrary.importVerifiedVaultOriginal(
                    at: staged.url,
                    media: media,
                    originalFilename: "Photo-Vault-\(manifest.objectID.uuidString.lowercased()).\(media.filenameExtension)"
                )
                guard succeeded else {
                    return exportError(command: "import-export", error: "photokit_completion_unresolved", exitCode: exitUnresolved, manifest: manifest)
                }
                do {
                    try reservation.markImported()
                } catch {
                    return exportError(command: "import-export", error: "journal_commit_unresolved", exitCode: exitUnresolved, manifest: manifest)
                }
                return exportResult(command: "import-export", manifest: manifest, status: "IMPORTED", exitCode: 0)
            }
        } catch {
            return exportError(command: "import-export", error: "import_unresolved", exitCode: exitUnresolved, manifest: manifest)
        }
    }

    private static func exportResult(command: String, manifest: VerifiedVaultExport, status: String, exitCode: Int32) -> Int32 {
        emit([
            "command": command,
            "objectId": manifest.objectID.uuidString.lowercased(),
            "sha256": manifest.sha256,
            "size": manifest.size,
            "status": status,
            "uploadId": manifest.uploadID.uuidString.lowercased()
        ], exitCode: exitCode)
    }

    private static func exportError(command: String, error: String, exitCode: Int32, manifest: VerifiedVaultExport? = nil) -> Int32 {
        var result: [String: Any] = ["command": command, "error": error, "status": "ERROR"]
        if let manifest {
            result["objectId"] = manifest.objectID.uuidString.lowercased()
            result["uploadId"] = manifest.uploadID.uuidString.lowercased()
            result["sha256"] = manifest.sha256
            result["size"] = manifest.size
        }
        return emit(result, exitCode: exitCode)
    }

    private static func verifyFixture() -> Int32 {
        do {
            let fixture = try readFixtureFromStandardInput()
            return emit([
                "bytes": fixture.count,
                "command": "verify-fixture",
                "sha256": VerifiedProbePNG.expectedSHA256,
                "status": "VERIFIED"
            ], exitCode: 0)
        } catch FixtureInputError.invalid {
            return emit(
                ["command": "verify-fixture", "error": "fixture_mismatch", "status": "ERROR"],
                exitCode: exitInvalidFixture
            )
        } catch {
            return emit(
                ["command": "verify-fixture", "error": "stdin_unavailable", "status": "ERROR"],
                exitCode: exitIO
            )
        }
    }

    private static func authorizePhotos() async -> Int32 {
        guard isAuthorizedTestAccount(), isInTestAccountGraphicalSession() else {
            return emit(
                ["command": "authorize-photos", "error": "account_or_graphical_session_mismatch", "status": "ERROR"],
                exitCode: exitPolicy
            )
        }
        guard !ProbePhotoLibrary.hasReadWriteAuthorization else {
            return emit(
                ["command": "authorize-photos", "error": "read_write_access_granted", "status": "ERROR"],
                exitCode: exitPolicy
            )
        }

        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)

        let status = ProbePhotoLibrary.addOnlyAuthorizationStatus()
        let resolvedStatus = status == .notDetermined
            ? await ProbePhotoLibrary.requestAddOnlyAuthorization()
            : status
        guard resolvedStatus == .authorized else {
            return emit(
                ["command": "authorize-photos", "error": "add_only_access_not_granted", "status": "ERROR"],
                exitCode: exitPolicy
            )
        }
        return emit(["command": "authorize-photos", "status": "AUTHORIZED"], exitCode: 0)
    }

    private static func importFixture(runID: UUID) async -> Int32 {
        guard isAuthorizedTestAccount() else {
            return emit(
                [
                    "command": "import-fixture",
                    "error": "account_mismatch",
                    "runId": runID.uuidString.lowercased(),
                    "status": "ERROR"
                ],
                exitCode: exitPolicy
            )
        }
        guard !ProbePhotoLibrary.hasReadWriteAuthorization else {
            return emit(
                [
                    "command": "import-fixture",
                    "error": "read_write_access_granted",
                    "runId": runID.uuidString.lowercased(),
                    "status": "ERROR"
                ],
                exitCode: exitPolicy
            )
        }
        guard ProbePhotoLibrary.addOnlyAuthorizationStatus() == .authorized else {
            return emit(
                [
                    "command": "import-fixture",
                    "error": "add_only_access_not_granted",
                    "runId": runID.uuidString.lowercased(),
                    "status": "ERROR"
                ],
                exitCode: exitPolicy
            )
        }

        let fixture: Data
        do {
            fixture = try readFixtureFromStandardInput()
        } catch FixtureInputError.invalid {
            return emit(
                [
                    "command": "import-fixture",
                    "error": "fixture_mismatch",
                    "runId": runID.uuidString.lowercased(),
                    "status": "ERROR"
                ],
                exitCode: exitInvalidFixture
            )
        } catch {
            return emit(
                [
                    "command": "import-fixture",
                    "error": "stdin_unavailable",
                    "runId": runID.uuidString.lowercased(),
                    "status": "ERROR"
                ],
                exitCode: exitIO
            )
        }

        do {
            let journal = try ProbeRunJournal(root: journalDirectory())
            switch try journal.acquire(requestID: runID) {
            case .alreadyImported:
                return importedResult(runID: runID)
            case .pending:
                return importError(runID: runID, error: "run_unresolved", exitCode: exitUnresolved)
            case .acquired(let reservation):
                let succeeded = await ProbePhotoLibrary.importVerifiedPNG(
                    fixture,
                    originalFilename: "Photo-Vault-Import-Probe-\(runID.uuidString.lowercased()).png"
                )
                guard succeeded else {
                    return importError(
                        runID: runID,
                        error: "photokit_completion_unresolved",
                        exitCode: exitUnresolved
                    )
                }
                do {
                    try reservation.markImported()
                } catch {
                    return importError(
                        runID: runID,
                        error: "journal_commit_unresolved",
                        exitCode: exitUnresolved
                    )
                }
                return importedResult(runID: runID)
            }
        } catch {
            return importError(runID: runID, error: "journal_unavailable", exitCode: exitUnresolved)
        }
    }

    private static func importedResult(runID: UUID) -> Int32 {
        emit([
            "command": "import-fixture",
            "runId": runID.uuidString.lowercased(),
            "status": "IMPORTED"
        ], exitCode: 0)
    }

    private static func importError(runID: UUID, error: String, exitCode: Int32) -> Int32 {
        emit([
            "command": "import-fixture",
            "error": error,
            "runId": runID.uuidString.lowercased(),
            "status": "ERROR"
        ], exitCode: exitCode)
    }

    private static func readFixtureFromStandardInput() throws -> Data {
        let expectedByteCount = VerifiedProbePNG.expectedByteCount
        var fixture = Data(capacity: expectedByteCount)
        var buffer = [UInt8](repeating: 0, count: expectedByteCount + 1)

        while true {
            let capacity = expectedByteCount + 1 - fixture.count
            let count = buffer.withUnsafeMutableBytes { bytes in
                Darwin.read(STDIN_FILENO, bytes.baseAddress, min(bytes.count, capacity))
            }
            if count == 0 { break }
            if count < 0 {
                if errno == EINTR { continue }
                throw FixtureInputError.unavailable
            }
            guard fixture.count + count <= expectedByteCount else {
                throw FixtureInputError.invalid
            }
            fixture.append(contentsOf: buffer.prefix(count))
        }

        guard fixture.count == expectedByteCount else {
            throw FixtureInputError.invalid
        }
        do {
            return try VerifiedProbePNG.validate(fixture)
        } catch {
            throw FixtureInputError.invalid
        }
    }

    private static func isAuthorizedTestAccount() -> Bool {
        let realUID = getuid()
        return realUID == geteuid() && accountName(for: realUID) == accountName
    }

    private static func isInTestAccountGraphicalSession() -> Bool {
        guard let session = CGSessionCopyCurrentDictionary() as? [String: Any] else {
            return false
        }
        return session[kCGSessionUserIDKey] as? uid_t == getuid()
            && session[kCGSessionLoginDoneKey] as? Bool == true
    }

    private static func accountName(for uid: uid_t) -> String? {
        guard let account = getpwuid(uid) else { return nil }
        return String(cString: account.pointee.pw_name)
    }

    private static func journalDirectory() throws -> URL {
        try FileManager.default.url(
            for: .applicationSupportDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: true
        )
        .appendingPathComponent("PhotoImportProbeImportJournal", isDirectory: true)
    }

    private static func emit(_ object: [String: Any], exitCode: Int32) -> Int32 {
        guard var data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]) else {
            return exitIO
        }
        data.append(0x0A)
        do {
            try FileHandle.standardOutput.write(contentsOf: data)
            return exitCode
        } catch {
            return exitIO
        }
    }
}

private enum FixtureInputError: Error {
    case invalid
    case unavailable
}
