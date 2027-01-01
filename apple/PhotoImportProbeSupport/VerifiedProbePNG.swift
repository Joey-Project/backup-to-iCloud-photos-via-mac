import CryptoKit
import Darwin
import Foundation

public enum ProbeSupportError: Error, Equatable, Sendable {
    case invalidURL
    case invalidFixture
    case unavailable
    case corruptJournal
    case invalidReservation
}

public enum VerifiedProbePNG {
    public static let expectedByteCount = 475
    public static let expectedSHA256 = "d5a71e8d89040b8861be4ccb7e224beaafbc691a8b0920176a39018dd471d70f"

    /// Returns the exact bytes that were checked against the pinned fixture.
    public static func load(from url: URL) throws -> Data {
        guard url.isFileURL else {
            throw ProbeSupportError.invalidURL
        }
        let descriptor = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard descriptor >= 0 else {
            throw ProbeSupportError.unavailable
        }
        defer { close(descriptor) }

        var metadata = stat()
        guard fstat(descriptor, &metadata) == 0 else {
            throw ProbeSupportError.unavailable
        }
        guard (metadata.st_mode & mode_t(S_IFMT)) == mode_t(S_IFREG),
              metadata.st_size == Int64(expectedByteCount) else {
            throw ProbeSupportError.invalidFixture
        }

        var result = Data(capacity: expectedByteCount)
        var buffer = [UInt8](repeating: 0, count: 4_096)
        while true {
            let count = buffer.withUnsafeMutableBytes { bytes in
                Darwin.read(descriptor, bytes.baseAddress, bytes.count)
            }
            if count == 0 { break }
            if count < 0 {
                if errno == EINTR { continue }
                throw ProbeSupportError.unavailable
            }
            guard result.count + count <= expectedByteCount else {
                throw ProbeSupportError.invalidFixture
            }
            result.append(contentsOf: buffer.prefix(count))
        }

        return try validate(result)
    }

    /// Returns the bytes only when they match the pinned synthetic fixture.
    public static func validate(_ data: Data) throws -> Data {
        guard data.count == expectedByteCount,
              digest(data) == expectedSHA256 else {
            throw ProbeSupportError.invalidFixture
        }
        return data
    }
}

private func digest(_ data: Data) -> String {
    SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
}
