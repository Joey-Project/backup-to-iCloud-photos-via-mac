import CryptoKit
import CoreFoundation
import Darwin
import Foundation

public enum VaultExportError: Error, Equatable, Sendable {
    case invalidMetadata
    case invalidContent
    case fileIO
}

public struct StagedVaultOriginal: Sendable {
    public let url: URL
    public let directory: URL

    public init(url: URL, directory: URL) {
        self.url = url
        self.directory = directory
    }
}

/// A receiver export manifest and independently verified staging operation.
public struct VerifiedVaultExport: Sendable {
    public static let maximumSize = 512 * 1024 * 1024

    public let uploadID: UUID
    public let objectID: UUID
    public let sha256: String
    public let size: Int

    private init(uploadID: UUID, objectID: UUID, sha256: String, size: Int) {
        self.uploadID = uploadID
        self.objectID = objectID
        self.sha256 = sha256
        self.size = size
    }

    /// Parses the exact metadata object emitted by `VaultReceiver --json`.
    public static func parse(_ manifestJSON: String) throws -> Self {
        guard let data = manifestJSON.data(using: .utf8),
              let value = try? JSONSerialization.jsonObject(with: data),
              let metadata = value as? [String: Any],
              Set(metadata.keys) == Set(["uploadId", "objectId", "sha256", "size"]),
              let uploadString = metadata["uploadId"] as? String,
              let objectString = metadata["objectId"] as? String,
              let uploadID = UUID(uuidString: uploadString),
              let objectID = UUID(uuidString: objectString),
              let sha256 = metadata["sha256"] as? String,
              sha256.utf8.count == 64,
              sha256.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }),
              let number = metadata["size"] as? NSNumber,
              CFGetTypeID(number) != CFBooleanGetTypeID(),
              String(cString: number.objCType) != "d",
              number.doubleValue.rounded(.towardZero) == number.doubleValue,
              number.int64Value > 0,
              number.int64Value <= Int64(maximumSize) else {
            throw VaultExportError.invalidMetadata
        }

        return Self(uploadID: uploadID, objectID: objectID, sha256: sha256, size: number.intValue)
    }

    /// Reads and verifies the complete source without creating an output file.
    public func verify(source: FileHandle) throws {
        try Self.readAndVerify(source: source, size: size, sha256: sha256, sinkDescriptor: nil)
    }

    /// Copies stdin-like source bytes to a private exclusive file and verifies them before returning.
    public func stage(source: FileHandle, in directory: URL) throws -> StagedVaultOriginal {
        guard directory.isFileURL else { throw VaultExportError.fileIO }
        let directoryFD = directory.path.withCString { open($0, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC) }
        guard directoryFD >= 0 else { throw VaultExportError.fileIO }
        defer { _ = close(directoryFD) }

        var directoryInfo = stat()
        guard fstat(directoryFD, &directoryInfo) == 0,
              (directoryInfo.st_mode & mode_t(S_IFMT)) == mode_t(S_IFDIR) else {
            throw VaultExportError.fileIO
        }

        let childName = ".vault-export-\(UUID().uuidString.lowercased())"
        guard childName.withCString({ mkdirat(directoryFD, $0, mode_t(0o700)) }) == 0 else {
            throw VaultExportError.fileIO
        }
        let childURL = directory.appendingPathComponent(childName, isDirectory: true)
        let childFD = childName.withCString { openat(directoryFD, $0, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC) }
        guard childFD >= 0 else {
            childName.withCString { _ = unlinkat(directoryFD, $0, AT_REMOVEDIR) }
            throw VaultExportError.fileIO
        }
        defer { _ = close(childFD) }

        let stageName = "original"
        let stageFD = stageName.withCString { openat(childFD, $0, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, mode_t(0o600)) }
        guard stageFD >= 0 else {
            childName.withCString { _ = unlinkat(directoryFD, $0, AT_REMOVEDIR) }
            throw VaultExportError.fileIO
        }
        var keepStage = false
        defer {
            _ = close(stageFD)
            if !keepStage {
                stageName.withCString { _ = unlinkat(childFD, $0, 0) }
                _ = fsync(childFD)
                childName.withCString { _ = unlinkat(directoryFD, $0, AT_REMOVEDIR) }
                _ = fsync(directoryFD)
            }
        }

        try Self.readAndVerify(source: source, size: size, sha256: sha256, sinkDescriptor: stageFD)
        guard fsync(stageFD) == 0, fsync(childFD) == 0, fsync(directoryFD) == 0 else {
            throw VaultExportError.fileIO
        }
        keepStage = true
        return StagedVaultOriginal(
            url: childURL.appendingPathComponent(stageName, isDirectory: false),
            directory: childURL
        )
    }

    private static func readAndVerify(
        source: FileHandle,
        size: Int,
        sha256: String,
        sinkDescriptor: Int32?
    ) throws {
        var hasher = SHA256()
        var bytesRead = 0
        while true {
            let data: Data
            do {
                data = try source.read(upToCount: 64 * 1024) ?? Data()
            } catch {
                throw VaultExportError.fileIO
            }
            if data.isEmpty { break }
            guard data.count <= size - bytesRead else { throw VaultExportError.invalidContent }
            hasher.update(data: data)
            if let sinkDescriptor {
                try data.withUnsafeBytes { rawBuffer in
                    guard let baseAddress = rawBuffer.baseAddress else { return }
                    var offset = 0
                    while offset < rawBuffer.count {
                        let count = write(sinkDescriptor, baseAddress.advanced(by: offset), rawBuffer.count - offset)
                        if count < 0 {
                            if errno == EINTR { continue }
                            throw VaultExportError.fileIO
                        }
                        guard count > 0 else { throw VaultExportError.fileIO }
                        offset += count
                    }
                }
            }
            bytesRead += data.count
        }

        guard bytesRead == size else { throw VaultExportError.invalidContent }
        let actualDigest = hasher.finalize().map { String(format: "%02x", $0) }.joined()
        guard actualDigest == sha256 else { throw VaultExportError.invalidContent }
    }
}
