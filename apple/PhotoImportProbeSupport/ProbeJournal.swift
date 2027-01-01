import Darwin
import Foundation

public enum ProbeJournalState: Equatable, Sendable {
    case available
    case pending
    case imported
}

public struct ProbeReservation: Equatable, Sendable {
    fileprivate let id: UUID

    fileprivate init(id: UUID) {
        self.id = id
    }
}

public enum ProbeReserveResult: Equatable, Sendable {
    case reserved(ProbeReservation)
    case pending
    case imported
}

/// One-shot local journal. A pending reservation is never cleared automatically.
public struct ProbeJournal: Sendable {
    private static let markerPrefix = "home-photo-vault-probe-v1:"
    private static let pendingName = "photo-import-probe.pending"
    private static let importedName = "photo-import-probe.imported"

    private let directory: URL

    public init(directory: URL) throws {
        guard directory.isFileURL else {
            throw ProbeSupportError.invalidURL
        }
        let directory = directory.standardizedFileURL
        guard directory.path != "/" else {
            throw ProbeSupportError.invalidURL
        }
        try Self.ensurePrivateDirectory(directory)
        self.directory = directory
    }

    public func state() throws -> ProbeJournalState {
        switch try readSnapshot() {
        case .available: .available
        case .pending: .pending
        case .imported: .imported
        }
    }

    public func reserve() throws -> ProbeReserveResult {
        switch try readSnapshot() {
        case .pending:
            return .pending
        case .imported:
            return .imported
        case .available:
            break
        }

        let reservation = ProbeReservation(id: UUID())
        do {
            try publishMarker(Self.markerBytes(reservation.id), to: pendingURL)
            return .reserved(reservation)
        } catch is MarkerAlreadyExists {
            switch try readSnapshot() {
            case .pending: return .pending
            case .imported: return .imported
            case .available: throw ProbeSupportError.unavailable
            }
        }
    }

    /// Call only after the PhotoKit completion callback reports success.
    public func markImported(reservation: ProbeReservation) throws {
        switch try readSnapshot() {
        case .available:
            throw ProbeSupportError.invalidReservation
        case .pending(let pendingID):
            guard pendingID == reservation.id else {
                throw ProbeSupportError.invalidReservation
            }
        case .imported(let importedID):
            guard importedID == reservation.id else {
                throw ProbeSupportError.corruptJournal
            }
            return
        }

        do {
            try publishMarker(Self.markerBytes(reservation.id), to: importedURL)
        } catch is MarkerAlreadyExists {
            switch try readSnapshot() {
            case .imported(let importedID) where importedID == reservation.id:
                return
            default:
                throw ProbeSupportError.corruptJournal
            }
        }
    }

    private enum Snapshot {
        case available
        case pending(UUID)
        case imported(UUID)
    }

    private var pendingURL: URL {
        directory.appendingPathComponent(Self.pendingName, isDirectory: false)
    }

    private var importedURL: URL {
        directory.appendingPathComponent(Self.importedName, isDirectory: false)
    }

    private func readSnapshot() throws -> Snapshot {
        let pendingID = try readMarker(at: pendingURL)
        let importedID = try readMarker(at: importedURL)
        if let importedID {
            guard let pendingID, pendingID == importedID else {
                throw ProbeSupportError.corruptJournal
            }
            try Self.synchronizeDirectory(directory)
            return .imported(importedID)
        }
        if let pendingID {
            try Self.synchronizeDirectory(directory)
            return .pending(pendingID)
        }
        return .available
    }

    private func readMarker(at url: URL) throws -> UUID? {
        var linkMetadata = stat()
        if lstat(Self.path(url), &linkMetadata) != 0 {
            if errno == ENOENT { return nil }
            throw ProbeSupportError.unavailable
        }
        guard (linkMetadata.st_mode & mode_t(S_IFMT)) == mode_t(S_IFREG) else {
            throw ProbeSupportError.corruptJournal
        }

        let descriptor = open(Self.path(url), O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard descriptor >= 0 else {
            throw ProbeSupportError.unavailable
        }
        defer { close(descriptor) }
        var metadata = stat()
        guard fstat(descriptor, &metadata) == 0 else {
            throw ProbeSupportError.unavailable
        }
        guard (metadata.st_mode & mode_t(S_IFMT)) == mode_t(S_IFREG),
              metadata.st_size == Int64(Self.markerByteCount) else {
            throw ProbeSupportError.corruptJournal
        }

        var bytes = Data(capacity: Self.markerByteCount)
        var buffer = [UInt8](repeating: 0, count: Self.markerByteCount + 1)
        while true {
            let count = buffer.withUnsafeMutableBytes { rawBuffer in
                Darwin.read(descriptor, rawBuffer.baseAddress, rawBuffer.count)
            }
            if count == 0 { break }
            if count < 0 {
                if errno == EINTR { continue }
                throw ProbeSupportError.unavailable
            }
            guard bytes.count + count <= Self.markerByteCount else {
                throw ProbeSupportError.corruptJournal
            }
            bytes.append(contentsOf: buffer.prefix(count))
        }
        guard bytes.count == Self.markerByteCount,
              let text = String(data: bytes, encoding: .utf8),
              text.hasPrefix(Self.markerPrefix),
              text.hasSuffix("\n") else {
            throw ProbeSupportError.corruptJournal
        }
        let rawID = String(text.dropFirst(Self.markerPrefix.count).dropLast())
        guard let id = UUID(uuidString: rawID),
              text == Self.markerText(id) else {
            throw ProbeSupportError.corruptJournal
        }
        return id
    }

    private func publishMarker(_ contents: Data, to destination: URL) throws {
        let temporary = directory.appendingPathComponent(
            ".\(destination.lastPathComponent).\(UUID().uuidString).tmp",
            isDirectory: false
        )
        let descriptor = open(Self.path(temporary), O_CREAT | O_EXCL | O_WRONLY | O_NOFOLLOW, mode_t(0o600))
        guard descriptor >= 0 else {
            throw ProbeSupportError.unavailable
        }
        var descriptorOpen = true
        defer {
            if descriptorOpen { close(descriptor) }
            _ = unlink(Self.path(temporary))
        }

        try Self.writeAll(contents, to: descriptor)
        guard fsync(descriptor) == 0 else {
            throw ProbeSupportError.unavailable
        }
        guard close(descriptor) == 0 else {
            descriptorOpen = false
            throw ProbeSupportError.unavailable
        }
        descriptorOpen = false

        guard link(Self.path(temporary), Self.path(destination)) == 0 else {
            if errno == EEXIST {
                throw MarkerAlreadyExists()
            }
            throw ProbeSupportError.unavailable
        }
        try Self.synchronizeDirectory(directory)
        guard unlink(Self.path(temporary)) == 0 else {
            throw ProbeSupportError.unavailable
        }
        try Self.synchronizeDirectory(directory)
    }

    private static func ensurePrivateDirectory(_ url: URL) throws {
        let parent = url.deletingLastPathComponent()
        var parentMetadata = stat()
        guard stat(path(parent), &parentMetadata) == 0,
              (parentMetadata.st_mode & mode_t(S_IFMT)) == mode_t(S_IFDIR) else {
            throw ProbeSupportError.unavailable
        }

        if mkdir(path(url), mode_t(0o700)) != 0, errno != EEXIST {
            throw ProbeSupportError.unavailable
        }
        var metadata = stat()
        guard lstat(path(url), &metadata) == 0,
              (metadata.st_mode & mode_t(S_IFMT)) == mode_t(S_IFDIR),
              metadata.st_uid == getuid(),
              chmod(path(url), mode_t(0o700)) == 0 else {
            throw ProbeSupportError.unavailable
        }
        try synchronizeDirectory(parent)
    }

    private static func synchronizeDirectory(_ url: URL) throws {
        let descriptor = open(path(url), O_RDONLY | O_DIRECTORY)
        guard descriptor >= 0 else {
            throw ProbeSupportError.unavailable
        }
        defer { close(descriptor) }
        guard fsync(descriptor) == 0 else {
            throw ProbeSupportError.unavailable
        }
    }

    private static func writeAll(_ data: Data, to descriptor: Int32) throws {
        try data.withUnsafeBytes { bytes in
            guard let start = bytes.baseAddress else { return }
            var offset = 0
            while offset < bytes.count {
                let count = Darwin.write(descriptor, start.advanced(by: offset), bytes.count - offset)
                if count < 0 {
                    if errno == EINTR { continue }
                    throw ProbeSupportError.unavailable
                }
                guard count > 0 else {
                    throw ProbeSupportError.unavailable
                }
                offset += count
            }
        }
    }

    private static var markerByteCount: Int {
        markerPrefix.utf8.count + 36 + 1
    }

    private static func markerText(_ id: UUID) -> String {
        "\(markerPrefix)\(id.uuidString.lowercased())\n"
    }

    private static func markerBytes(_ id: UUID) -> Data {
        Data(markerText(id).utf8)
    }

    private static func path(_ url: URL) -> String {
        var value = url.standardizedFileURL.path
        while value.count > 1, value.hasSuffix("/") {
            value.removeLast()
        }
        return value
    }
}

private struct MarkerAlreadyExists: Error {}
