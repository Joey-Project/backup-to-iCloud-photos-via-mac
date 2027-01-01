import CryptoKit
import Darwin
import Foundation

final class ProcessLock {
    private let descriptor: Int32

    init(url: URL) throws {
        let descriptor = open(url.path, O_CREAT | O_RDWR | O_NOFOLLOW, mode_t(0o600))
        guard descriptor >= 0 else {
            throw FileSystemFailure(code: errno)
        }
        self.descriptor = descriptor

        var metadata = stat()
        guard fstat(descriptor, &metadata) == 0,
              (metadata.st_mode & mode_t(S_IFMT)) == mode_t(S_IFREG),
              metadata.st_nlink == 1,
              fchmod(descriptor, mode_t(0o600)) == 0 else {
            close(descriptor)
            throw StorageError.unavailable
        }
        guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
            close(descriptor)
            throw StorageError.lockUnavailable
        }
    }

    deinit {
        flock(descriptor, LOCK_UN)
        close(descriptor)
    }
}

struct FileSystemFailure: Error {
    let code: Int32

    var storageError: StorageError {
        if code == ENOSPC || code == EDQUOT {
            return .insufficientSpace
        }
        return .unavailable
    }
}

struct FileDigest {
    let size: Int64
    let sha256: String
}

func ensurePrivateDirectory(_ url: URL, beforeParentSync: (() throws -> Void)? = nil) throws {
    let target = url.standardizedFileURL
    var missing: [URL] = []
    var cursor = target

    while true {
        var metadata = stat()
        if lstat(cursor.path, &metadata) == 0 {
            if (metadata.st_mode & mode_t(S_IFMT)) == mode_t(S_IFDIR) {
                break
            }
            if cursor != target,
               (metadata.st_mode & mode_t(S_IFMT)) == mode_t(S_IFLNK),
               stat(cursor.path, &metadata) == 0,
               (metadata.st_mode & mode_t(S_IFMT)) == mode_t(S_IFDIR) {
                break
            }
            throw StorageError.unavailable
        }
        guard errno == ENOENT else {
            throw FileSystemFailure(code: errno)
        }
        missing.append(cursor)
        let parent = cursor.deletingLastPathComponent()
        guard parent != cursor else {
            throw StorageError.unavailable
        }
        cursor = parent
    }

    for directory in missing.reversed() {
        if mkdir(directory.path, mode_t(0o700)) != 0, errno != EEXIST {
            throw FileSystemFailure(code: errno)
        }
        var metadata = stat()
        guard lstat(directory.path, &metadata) == 0,
              (metadata.st_mode & mode_t(S_IFMT)) == mode_t(S_IFDIR),
              chmod(directory.path, mode_t(0o700)) == 0 else {
            throw StorageError.unavailable
        }
        if directory != target {
            try synchronizeDirectory(directory.deletingLastPathComponent())
        }
    }

    var metadata = stat()
    guard lstat(target.path, &metadata) == 0,
          (metadata.st_mode & mode_t(S_IFMT)) == mode_t(S_IFDIR),
          chmod(target.path, mode_t(0o700)) == 0 else {
        throw StorageError.unavailable
    }
    try beforeParentSync?()
    // Always sync even when the directory already existed. A prior attempt may
    // have created it and stopped before making the parent entry durable.
    try synchronizeDirectory(target.deletingLastPathComponent())
}

func ensureRegularFileOrMissing(_ url: URL) throws {
    var metadata = stat()
    if lstat(url.path, &metadata) != 0 {
        if errno == ENOENT {
            return
        }
        throw FileSystemFailure(code: errno)
    }
    guard (metadata.st_mode & mode_t(S_IFMT)) == mode_t(S_IFREG) else {
        throw StorageError.unavailable
    }
}

func synchronizeDirectory(_ url: URL) throws {
    let descriptor = open(url.path, O_RDONLY | O_DIRECTORY)
    guard descriptor >= 0 else {
        throw FileSystemFailure(code: errno)
    }
    defer { close(descriptor) }
    guard fsync(descriptor) == 0 else {
        throw FileSystemFailure(code: errno)
    }
}

func writeAll(_ data: Data, to descriptor: Int32) throws {
    try data.withUnsafeBytes { bytes in
        guard let start = bytes.baseAddress else { return }
        var offset = 0
        while offset < bytes.count {
            let count = Darwin.write(descriptor, start.advanced(by: offset), bytes.count - offset)
            if count < 0 {
                if errno == EINTR { continue }
                throw FileSystemFailure(code: errno)
            }
            guard count > 0 else {
                throw FileSystemFailure(code: EIO)
            }
            offset += count
        }
    }
}

func createTemporaryFile(in directory: URL, prefix: String) throws -> (URL, Int32) {
    for _ in 0..<8 {
        let url = directory.appendingPathComponent("\(prefix)-\(UUID().uuidString).tmp", isDirectory: false)
        let descriptor = open(url.path, O_CREAT | O_EXCL | O_WRONLY | O_NOFOLLOW, mode_t(0o600))
        if descriptor >= 0 {
            return (url, descriptor)
        }
        if errno != EEXIST {
            throw FileSystemFailure(code: errno)
        }
    }
    throw StorageError.unavailable
}

func publishNoReplace(
    temporary: URL,
    destination: URL,
    afterLinkBeforeDirectorySync: (() throws -> Void)? = nil
) throws {
    guard link(temporary.path, destination.path) == 0 else {
        throw FileSystemFailure(code: errno)
    }
    try afterLinkBeforeDirectorySync?()
    try synchronizeDirectory(destination.deletingLastPathComponent())
    guard unlink(temporary.path) == 0 else {
        throw FileSystemFailure(code: errno)
    }
    try synchronizeDirectory(temporary.deletingLastPathComponent())
}

func synchronizePublishedFileEntry(
    at url: URL,
    beforeDirectorySync: (() throws -> Void)? = nil
) throws {
    try beforeDirectorySync?()
    try synchronizeDirectory(url.deletingLastPathComponent())
}

func removeTemporaryFile(_ url: URL?) {
    guard let url else { return }
    _ = unlink(url.path)
}

func inspectFile(
    at url: URL,
    expectedSize: Int64? = nil,
    consume: ((Data) throws -> Void)? = nil
) throws -> FileDigest {
    let descriptor = open(url.path, O_RDONLY | O_NOFOLLOW)
    guard descriptor >= 0 else {
        if errno == ELOOP {
            throw StorageError.integrityFailure
        }
        throw FileSystemFailure(code: errno)
    }
    defer { close(descriptor) }

    var metadata = stat()
    guard fstat(descriptor, &metadata) == 0,
          (metadata.st_mode & mode_t(S_IFMT)) == mode_t(S_IFREG) else {
        throw StorageError.integrityFailure
    }
    if let expectedSize, metadata.st_size != expectedSize {
        throw StorageError.integrityFailure
    }

    var hasher = SHA256()
    var total: Int64 = 0
    var buffer = [UInt8](repeating: 0, count: 1_048_576)
    while true {
        let count = buffer.withUnsafeMutableBytes { bytes in
            Darwin.read(descriptor, bytes.baseAddress, bytes.count)
        }
        if count == 0 { break }
        if count < 0 {
            if errno == EINTR { continue }
            throw FileSystemFailure(code: errno)
        }
        let data = Data(buffer[0..<count])
        total += Int64(count)
        hasher.update(data: data)
        try consume?(data)
    }
    guard total == metadata.st_size else {
        throw StorageError.integrityFailure
    }
    return FileDigest(size: total, sha256: hex(Array(hasher.finalize())))
}

func hex(_ bytes: [UInt8]) -> String {
    bytes.map { String(format: "%02x", $0) }.joined()
}

func base64URL(_ data: Data) -> String {
    data.base64EncodedString()
        .replacingOccurrences(of: "+", with: "-")
        .replacingOccurrences(of: "/", with: "_")
        .replacingOccurrences(of: "=", with: "")
}

func mapStorageError(_ error: Error) -> StorageError {
    if let error = error as? StorageError {
        return error
    }
    if let error = error as? FileSystemFailure {
        return error.storageError
    }
    if let error = error as? SQLiteFailure {
        return error.storageError
    }
    return .unavailable
}
