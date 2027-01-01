import Darwin
import Foundation

public enum ProbeJournalState: Equatable, Sendable {
    case available
    case pending
    case imported
}

public struct ProbeReservation: Equatable, Sendable {
    fileprivate let id: UUID
    fileprivate let directory: URL
    fileprivate let lock: ProbeJournalLock

    fileprivate init(id: UUID, directory: URL, lock: ProbeJournalLock) {
        self.id = id
        self.directory = directory
        self.lock = lock
    }

    public static func == (lhs: ProbeReservation, rhs: ProbeReservation) -> Bool {
        lhs.id == rhs.id && lhs.directory == rhs.directory
    }
}

public enum ProbeReserveResult: Equatable, Sendable {
    case reserved(ProbeReservation)
    case pending
    case imported
}

/// One-shot local journal. A pending reservation is never cleared automatically.
/// The returned reservation retains the cross-process journal lock until it is
/// released, so callers can hold it across the PhotoKit operation.
public struct ProbeJournal: Sendable {
    fileprivate static let markerPrefix = "home-photo-vault-probe-v1:"
    private static let pendingName = "photo-import-probe.pending"
    private static let importedName = "photo-import-probe.imported"

    fileprivate let directory: URL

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
        try readState()
    }

    fileprivate func readState() throws -> ProbeJournalState {
        switch try readSnapshot() {
        case .available:
            return try ProbeRunJournal.hasUnresolvedRun(in: directory) ? .pending : .available
        case .pending:
            return .pending
        case .imported:
            return .imported
        }
    }

    public func reserve() throws -> ProbeReserveResult {
        guard let lock = try ProbeJournalLock.acquire(in: directory) else {
            return .pending
        }

        switch try readSnapshot() {
        case .pending:
            return .pending
        case .imported:
            return .imported
        case .available:
            break
        }

        if try ProbeRunJournal.hasUnresolvedRun(in: directory) {
            return .pending
        }

        let reservation = ProbeReservation(id: UUID(), directory: directory, lock: lock)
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
        guard reservation.directory == directory else {
            throw ProbeSupportError.invalidReservation
        }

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
        let pendingID = try Self.readMarker(at: pendingURL)
        let importedID = try Self.readMarker(at: importedURL)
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

    fileprivate static func readMarker(at url: URL, prefix: String = markerPrefix) throws -> UUID? {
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
              metadata.st_uid == getuid(),
              (metadata.st_mode & mode_t(0o777)) == mode_t(0o600),
              metadata.st_size == Int64(markerByteCount(prefix: prefix)) else {
            throw ProbeSupportError.corruptJournal
        }

        var bytes = Data(capacity: markerByteCount(prefix: prefix))
        var buffer = [UInt8](repeating: 0, count: markerByteCount(prefix: prefix) + 1)
        while true {
            let count = buffer.withUnsafeMutableBytes { rawBuffer in
                Darwin.read(descriptor, rawBuffer.baseAddress, rawBuffer.count)
            }
            if count == 0 { break }
            if count < 0 {
                if errno == EINTR { continue }
                throw ProbeSupportError.unavailable
            }
            guard bytes.count + count <= markerByteCount(prefix: prefix) else {
                throw ProbeSupportError.corruptJournal
            }
            bytes.append(contentsOf: buffer.prefix(count))
        }
        guard bytes.count == markerByteCount(prefix: prefix),
              let text = String(data: bytes, encoding: .utf8),
              text.hasPrefix(prefix),
              text.hasSuffix("\n") else {
            throw ProbeSupportError.corruptJournal
        }
        let rawID = String(text.dropFirst(prefix.count).dropLast())
        guard let id = UUID(uuidString: rawID),
              text == Self.markerText(id, prefix: prefix) else {
            throw ProbeSupportError.corruptJournal
        }
        return id
    }

    fileprivate func publishMarker(_ contents: Data, to destination: URL) throws {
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
        try synchronizeDirectory(url)
        try synchronizeDirectory(parent)
    }

    fileprivate static func synchronizeDirectory(_ url: URL) throws {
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

    private static func markerByteCount(prefix: String = markerPrefix) -> Int {
        prefix.utf8.count + 36 + 1
    }

    private static func markerText(_ id: UUID, prefix: String = markerPrefix) -> String {
        "\(prefix)\(id.uuidString.lowercased())\n"
    }

    fileprivate static func markerBytes(_ id: UUID, prefix: String = markerPrefix) -> Data {
        Data(markerText(id, prefix: prefix).utf8)
    }

    fileprivate static func path(_ url: URL) -> String {
        var value = url.standardizedFileURL.path
        while value.count > 1, value.hasSuffix("/") {
            value.removeLast()
        }
        return value
    }
}

private struct MarkerAlreadyExists: Error {}

public enum ProbeRunAcquireResult: Equatable, Sendable {
    case acquired(ProbeRunReservation)
    case alreadyImported
    case pending
}

/// A request-scoped reservation. Keep it alive through the PhotoKit operation;
/// an unresolved marker remains durable if the process exits before completion.
public struct ProbeRunReservation: Equatable, Sendable {
    fileprivate let id: UUID
    fileprivate let directory: URL
    fileprivate let lock: ProbeJournalLock

    fileprivate init(id: UUID, directory: URL, lock: ProbeJournalLock) {
        self.id = id
        self.directory = directory
        self.lock = lock
    }

    public static func == (lhs: ProbeRunReservation, rhs: ProbeRunReservation) -> Bool {
        lhs.id == rhs.id && lhs.directory == rhs.directory
    }

    /// Call only after PhotoKit reports successful completion.
    public func markImported() throws {
        defer { withExtendedLifetime(lock) {} }
        let pendingURL = Self.markerURL(id: id, state: "pending", in: directory)
        let importedURL = Self.markerURL(id: id, state: "imported", in: directory)
        guard try ProbeJournal.readMarker(at: pendingURL, prefix: ProbeRunJournal.markerPrefix) == id else {
            throw ProbeSupportError.invalidReservation
        }
        if let importedID = try ProbeJournal.readMarker(at: importedURL, prefix: ProbeRunJournal.markerPrefix) {
            guard importedID == id else {
                throw ProbeSupportError.corruptJournal
            }
            try ProbeJournal.synchronizeDirectory(directory)
            return
        }

        do {
            try ProbeJournal(directory: directory).publishMarker(
                ProbeJournal.markerBytes(id, prefix: ProbeRunJournal.markerPrefix),
                to: importedURL
            )
        } catch is MarkerAlreadyExists {
            guard try ProbeJournal.readMarker(at: importedURL, prefix: ProbeRunJournal.markerPrefix) == id else {
                throw ProbeSupportError.corruptJournal
            }
            try ProbeJournal.synchronizeDirectory(directory)
        }
    }

    fileprivate static func markerURL(id: UUID, state: String, in directory: URL) -> URL {
        directory.appendingPathComponent(
            "\(ProbeRunJournal.markerFilePrefix)\(id.uuidString.lowercased()).\(state)",
            isDirectory: false
        )
    }
}

/// Durable per-request Photos import journal sharing the legacy GUI journal's
/// directory and lock. An unresolved attempt blocks every later import.
public struct ProbeRunJournal: Sendable {
    fileprivate static let markerPrefix = "home-photo-vault-probe-run-v1:"
    fileprivate static let markerFilePrefix = "photo-import-probe.run."
    private static let exportBindingPrefix = "photo-import-probe.object."
    private static let exportBindingTextPrefix = "home-photo-vault-export-binding-v1:"

    private let directory: URL

    public init(root: URL) throws {
        let journal = try ProbeJournal(directory: root)
        self.directory = journal.directory
    }

    public func acquire(requestID: UUID) throws -> ProbeRunAcquireResult {
        guard let lock = try ProbeJournalLock.acquire(in: directory) else {
            return .pending
        }

        guard try Self.readExportBinding(for: requestID, in: directory) == nil else {
            throw ProbeSupportError.corruptJournal
        }

        let legacyJournal = try ProbeJournal(directory: directory)
        let legacyState = try legacyJournal.readState()
        let runStates = try Self.readRunStates(in: directory)
        if runStates[requestID] == .imported {
            return .alreadyImported
        }
        if runStates[requestID] == .pending {
            return .pending
        }
        if legacyState == .pending || runStates.values.contains(.pending) {
            return .pending
        }

        let reservation = ProbeRunReservation(id: requestID, directory: directory, lock: lock)
        let pendingURL = ProbeRunReservation.markerURL(id: requestID, state: "pending", in: directory)
        do {
            try legacyJournal.publishMarker(
                ProbeJournal.markerBytes(requestID, prefix: Self.markerPrefix),
                to: pendingURL
            )
        } catch is MarkerAlreadyExists {
            switch try Self.readRunStates(in: directory)[requestID] {
            case .imported: return .alreadyImported
            case .pending: return .pending
            case nil: throw ProbeSupportError.unavailable
            }
        }
        return .acquired(reservation)
    }

    /// Acquires the durable import slot identified by the receiver object ID.
    /// The upload ID is deliberately excluded so an identical receiver object
    /// remains the same import across separate upload requests.
    public func acquire(export: VerifiedVaultExport) throws -> ProbeRunAcquireResult {
        let objectID = export.objectID
        let expectedBinding = ExportBinding(sha256: export.sha256, size: export.size)
        guard let lock = try ProbeJournalLock.acquire(in: directory) else {
            return .pending
        }

        let legacyJournal = try ProbeJournal(directory: directory)
        let legacyState = try legacyJournal.readState()
        let runStates = try Self.readRunStates(in: directory)
        let existingBinding = try Self.readExportBinding(for: objectID, in: directory)
        if let existingBinding, existingBinding != expectedBinding {
            throw ProbeSupportError.corruptJournal
        }
        if existingBinding == nil, runStates[objectID] != nil {
            // A pre-binding run with this UUID cannot prove it imported this object.
            throw ProbeSupportError.corruptJournal
        }
        if existingBinding != nil, runStates[objectID] == .imported {
            return .alreadyImported
        }
        if runStates[objectID] == .pending {
            return .pending
        }
        if legacyState == .pending || runStates.values.contains(.pending) {
            return .pending
        }

        if existingBinding == nil {
            do {
                try legacyJournal.publishMarker(
                    Self.exportBindingBytes(objectID: objectID, binding: expectedBinding),
                    to: Self.exportBindingURL(id: objectID, in: directory)
                )
            } catch is MarkerAlreadyExists {
                guard try Self.readExportBinding(for: objectID, in: directory) == expectedBinding else {
                    throw ProbeSupportError.corruptJournal
                }
            }
        }

        let reservation = ProbeRunReservation(id: objectID, directory: directory, lock: lock)
        let pendingURL = ProbeRunReservation.markerURL(id: objectID, state: "pending", in: directory)
        do {
            try legacyJournal.publishMarker(
                ProbeJournal.markerBytes(objectID, prefix: Self.markerPrefix),
                to: pendingURL
            )
        } catch is MarkerAlreadyExists {
            switch try Self.readRunStates(in: directory)[objectID] {
            case .imported:
                guard try Self.readExportBinding(for: objectID, in: directory) == expectedBinding else {
                    throw ProbeSupportError.corruptJournal
                }
                return .alreadyImported
            case .pending: return .pending
            case nil: throw ProbeSupportError.unavailable
            }
        }
        return .acquired(reservation)
    }

    fileprivate static func hasUnresolvedRun(in directory: URL) throws -> Bool {
        try readRunStates(in: directory).values.contains(.pending)
    }

    private enum RunState: Equatable {
        case pending
        case imported
    }

    private struct ExportBinding: Equatable {
        let sha256: String
        let size: Int
    }

    private static func exportBindingURL(id: UUID, in directory: URL) -> URL {
        directory.appendingPathComponent(
            "\(exportBindingPrefix)\(id.uuidString.lowercased()).binding",
            isDirectory: false
        )
    }

    private static func exportBindingBytes(objectID: UUID, binding: ExportBinding) -> Data {
        Data("\(exportBindingTextPrefix)\(objectID.uuidString.lowercased()):\(binding.sha256):\(binding.size)\n".utf8)
    }

    private static func readExportBinding(for objectID: UUID, in directory: URL) throws -> ExportBinding? {
        let url = exportBindingURL(id: objectID, in: directory)
        let path = ProbeJournal.path(url)
        var linkMetadata = stat()
        if lstat(path, &linkMetadata) != 0 {
            if errno == ENOENT { return nil }
            throw ProbeSupportError.unavailable
        }
        guard (linkMetadata.st_mode & mode_t(S_IFMT)) == mode_t(S_IFREG) else {
            throw ProbeSupportError.corruptJournal
        }
        let descriptor = open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard descriptor >= 0 else { throw ProbeSupportError.unavailable }
        defer { close(descriptor) }
        var metadata = stat()
        guard fstat(descriptor, &metadata) == 0 else { throw ProbeSupportError.unavailable }
        guard (metadata.st_mode & mode_t(S_IFMT)) == mode_t(S_IFREG),
              metadata.st_uid == getuid(),
              (metadata.st_mode & mode_t(0o777)) == mode_t(0o600),
              metadata.st_size > 0,
              metadata.st_size <= 256 else {
            throw ProbeSupportError.corruptJournal
        }

        var bytes = Data()
        var buffer = [UInt8](repeating: 0, count: 257)
        while true {
            let count = buffer.withUnsafeMutableBytes { Darwin.read(descriptor, $0.baseAddress, $0.count) }
            if count == 0 { break }
            if count < 0 {
                if errno == EINTR { continue }
                throw ProbeSupportError.unavailable
            }
            guard bytes.count + count <= 256 else { throw ProbeSupportError.corruptJournal }
            bytes.append(contentsOf: buffer.prefix(count))
        }
        guard let text = String(data: bytes, encoding: .utf8),
              text.hasPrefix(exportBindingTextPrefix), text.hasSuffix("\n") else {
            throw ProbeSupportError.corruptJournal
        }
        let fields = text.dropFirst(exportBindingTextPrefix.count).dropLast().split(separator: ":", omittingEmptySubsequences: false)
        guard fields.count == 3,
              let recordedID = UUID(uuidString: String(fields[0])),
              recordedID == objectID,
              String(fields[0]) == objectID.uuidString.lowercased(),
              fields[1].count == 64,
              fields[1].allSatisfy({ ("0"..."9").contains($0) || ("a"..."f").contains($0) }),
              let size = Int(fields[2]), size > 0, size <= VerifiedVaultExport.maximumSize,
              String(size) == fields[2] else {
            throw ProbeSupportError.corruptJournal
        }
        return ExportBinding(sha256: String(fields[1]), size: size)
    }

    private static func readRunStates(in directory: URL) throws -> [UUID: RunState] {
        let names: [String]
        do {
            names = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        } catch {
            throw ProbeSupportError.unavailable
        }

        var identifiers = Set<UUID>()
        for name in names where name.hasPrefix(markerFilePrefix) {
            let state: String
            if name.hasSuffix(".pending") {
                state = "pending"
            } else if name.hasSuffix(".imported") {
                state = "imported"
            } else {
                throw ProbeSupportError.corruptJournal
            }
            let rawID = String(name.dropFirst(markerFilePrefix.count).dropLast(state.count + 1))
            guard let id = UUID(uuidString: rawID),
                  rawID == id.uuidString.lowercased(),
                  name == "\(markerFilePrefix)\(rawID).\(state)" else {
                throw ProbeSupportError.corruptJournal
            }
            identifiers.insert(id)
        }

        var result: [UUID: RunState] = [:]
        for id in identifiers {
            let pendingURL = ProbeRunReservation.markerURL(id: id, state: "pending", in: directory)
            let importedURL = ProbeRunReservation.markerURL(id: id, state: "imported", in: directory)
            let pendingID = try ProbeJournal.readMarker(at: pendingURL, prefix: markerPrefix)
            let importedID = try ProbeJournal.readMarker(at: importedURL, prefix: markerPrefix)
            if let importedID {
                guard pendingID == importedID else {
                    throw ProbeSupportError.corruptJournal
                }
                result[id] = .imported
            } else if pendingID != nil {
                result[id] = .pending
            } else {
                throw ProbeSupportError.corruptJournal
            }
        }
        return result
    }
}

fileprivate final class ProbeJournalLock: @unchecked Sendable {
    private let descriptor: Int32

    private init(descriptor: Int32) {
        self.descriptor = descriptor
    }

    deinit {
        close(descriptor)
    }

    static func acquire(in directory: URL) throws -> ProbeJournalLock? {
        let lockURL = directory.appendingPathComponent("photo-import-probe.lock", isDirectory: false)
        let descriptor = open(
            ProbeJournal.path(lockURL),
            O_CREAT | O_RDWR | O_NOFOLLOW | O_NONBLOCK,
            mode_t(0o600)
        )
        guard descriptor >= 0 else {
            throw ProbeSupportError.unavailable
        }

        var isOpen = true
        defer {
            if isOpen { close(descriptor) }
        }
        var metadata = stat()
        guard fstat(descriptor, &metadata) == 0 else {
            throw ProbeSupportError.unavailable
        }
        guard (metadata.st_mode & mode_t(S_IFMT)) == mode_t(S_IFREG),
              metadata.st_uid == getuid() else {
            throw ProbeSupportError.corruptJournal
        }
        guard fchmod(descriptor, mode_t(0o600)) == 0,
              fsync(descriptor) == 0 else {
            throw ProbeSupportError.unavailable
        }
        if flock(descriptor, LOCK_EX | LOCK_NB) != 0 {
            let lockError = errno
            if lockError == EWOULDBLOCK || lockError == EAGAIN {
                return nil
            }
            throw ProbeSupportError.unavailable
        }
        try ProbeJournal.synchronizeDirectory(directory)
        isOpen = false
        return ProbeJournalLock(descriptor: descriptor)
    }
}
