import CryptoKit
import Darwin
import Foundation
import NIOCore
import Vapor
import VaultStorage
import XCTVapor
import XCTest
@testable import VaultReceiver

final class ReceiverApplicationTests: XCTestCase {
    func testLANUnixSocketPathRequiresPrivateCanonicalUnusedPath() throws {
        let root = URL(fileURLWithPath: "/private/tmp/vlt-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        XCTAssertEqual(chmod(root.path, 0o700), 0)
        let socketPath = root.appendingPathComponent("receiver.sock").path
        XCTAssertTrue(LANUnixSocketPath.isSafeAndUnused(socketPath))
        XCTAssertFalse(LANUnixSocketPath.isPrivateSocket(socketPath))
        XCTAssertFalse(LANUnixSocketPath.isSafeAndUnused(root.path + "/../" + root.lastPathComponent + "/receiver.sock"))
        XCTAssertEqual(chmod(root.path, 0o755), 0)
        XCTAssertFalse(LANUnixSocketPath.isSafeAndUnused(socketPath))
        XCTAssertEqual(chmod(root.path, 0o700), 0)
        try Data("existing".utf8).write(to: URL(fileURLWithPath: socketPath))
        XCTAssertFalse(LANUnixSocketPath.isSafeAndUnused(socketPath))
    }

    func testLANReceiverIsIsolatedAndRejectsAllOriginsAndProxyHeaders() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("vault-lan-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let ownerID = "lan-\(UUID().uuidString.lowercased())"
        let token = String(repeating: "a", count: 64)
        let store = try VaultStore(root: root.appendingPathComponent("vault"), ownerID: ownerID)
        let app = try await ReceiverApplication.makeLAN(store: store, token: token)
        defer { Task { try? await app.asyncShutdown() } }

        try await app.test(.GET, "/api/lan-v1/session", headers: lanHeaders(token: token)) { response in
            XCTAssertEqual(response.status, .ok)
            XCTAssertEqual(response.headers.first(name: "cache-control"), "no-store")
            XCTAssertEqual(try response.content.decode(SessionResponse.self).ownerId, ownerID)
        }
        try await app.test(.GET, "/api/lan-v1/session", headers: lanHeaders()) { response in
            XCTAssertEqual(response.status, .unauthorized)
        }
        var withOrigin = lanHeaders(token: token)
        withOrigin.add(name: "Origin", value: "http://localhost")
        try await app.test(.GET, "/api/lan-v1/session", headers: withOrigin) { response in
            XCTAssertEqual(response.status, .forbidden)
        }
        var forwarded = lanHeaders(token: token)
        forwarded.add(name: "X-Forwarded-For", value: "127.0.0.1")
        try await app.test(.GET, "/api/lan-v1/session", headers: forwarded) { response in
            XCTAssertEqual(response.status, .forbidden)
        }
        try await app.test(.GET, "/api/local-v1/session", headers: lanHeaders(token: token)) { response in
            XCTAssertEqual(response.status, .notFound)
        }
        try await app.test(.GET, "/health", headers: lanHeaders(token: token)) { response in
            XCTAssertEqual(response.status, .notFound)
        }
    }

    func testSessionIsNoStoreAndStaticWebCanBeCached() async throws {
        try await withReceiver { app, token in
            try await app.test(
                .GET,
                "/api/local-v1/session",
                headers: headers(token: token)
            ) { response in
                XCTAssertEqual(response.status, .ok)
                XCTAssertEqual(response.headers.first(name: "cache-control"), "no-store")
                let session = try response.content.decode(SessionResponse.self)
                XCTAssertEqual(session.ownerId, "local-fixture")
                XCTAssertEqual(try ReceiverApplication.signingKeyFingerprint(for: session).count, 64)
            }

            try await app.test(.GET, "/", headers: headers()) { response in
                XCTAssertEqual(response.status, .ok)
                XCTAssertEqual(response.body.string, "<!doctype html><title>fixture</title>")
                XCTAssertFalse(response.headers.first(name: "cache-control")?.contains("no-store") ?? false)
            }
        }
    }

    func testEveryAPIPathRequiresAuthAndRejectsProxyOrCrossOriginHeaders() async throws {
        try await withReceiver { app, token in
            for path in [
                "/api/local-v1/session",
                "/api/local-v1/unknown",
                "//api/local-v1/session",
                "/api//local-v1/session",
            ] {
                try await app.test(.GET, path, headers: headers()) { response in
                    XCTAssertEqual(response.status, .unauthorized, path)
                    XCTAssertEqual(response.headers.first(name: "cache-control"), "no-store")
                }
            }

            var crossOrigin = headers(token: token)
            crossOrigin.replaceOrAdd(name: "Origin", value: "http://example.invalid")
            try await app.test(.GET, "/api/local-v1/session", headers: crossOrigin) { response in
                XCTAssertEqual(response.status, .forbidden)
                XCTAssertEqual(response.headers.first(name: "cache-control"), "no-store")
            }

            var forwarded = headers(token: token)
            forwarded.add(name: "CF-Access-Jwt-Assertion", value: "untrusted")
            try await app.test(.GET, "/api/local-v1/session", headers: forwarded) { response in
                XCTAssertEqual(response.status, .forbidden)
                XCTAssertEqual(response.headers.first(name: "cache-control"), "no-store")
            }
        }
    }

    func testUploadLifecycleAndManifestLimit() async throws {
        try await withReceiver { app, token in
            let body = Data((0..<37_123).map { UInt8($0 % 251) })
            let requestID = UUID()
            let manifest = UploadManifestFixture(
                requestId: requestID,
                sha256: digest(body),
                size: body.count
            )
            var jsonHeaders = headers(token: token)
            jsonHeaders.replaceOrAdd(name: "Content-Type", value: "application/json")
            var manifestBuffer = ByteBufferAllocator().buffer(capacity: 256)
            manifestBuffer.writeBytes(try JSONEncoder().encode(manifest))

            var uploadID: UUID?
            try await app.test(
                .POST,
                "/api/local-v1/uploads",
                headers: jsonHeaders,
                body: manifestBuffer
            ) { response in
                XCTAssertEqual(response.status, .ok)
                XCTAssertEqual(response.headers.first(name: "cache-control"), "no-store")
                let status = try response.content.decode(UploadStatus.self)
                XCTAssertEqual(status.state, .receiving)
                XCTAssertEqual(status.received, [])
                uploadID = status.uploadId
            }
            let createdUploadID = try XCTUnwrap(uploadID)

            var chunkHeaders = headers(token: token)
            chunkHeaders.replaceOrAdd(name: "Content-Type", value: "application/octet-stream")
            var chunkBuffer = ByteBufferAllocator().buffer(capacity: body.count)
            chunkBuffer.writeBytes(body)
            try await app.test(
                .PUT,
                "/api/local-v1/uploads/\(createdUploadID.uuidString.lowercased())/chunks/0",
                headers: chunkHeaders,
                body: chunkBuffer
            ) { response in
                XCTAssertEqual(response.status, .ok)
                XCTAssertEqual(response.headers.first(name: "cache-control"), "no-store")
                XCTAssertEqual(try response.content.decode(ChunkAck.self).index, 0)
            }

            try await app.test(
                .POST,
                "/api/local-v1/uploads/\(createdUploadID.uuidString.lowercased())/commit",
                headers: headers(token: token)
            ) { response in
                XCTAssertEqual(response.status, .ok)
                XCTAssertEqual(response.headers.first(name: "cache-control"), "no-store")
                let status = try response.content.decode(UploadStatus.self)
                XCTAssertEqual(status.state, .durable)
                XCTAssertNotNil(status.receipt)
            }

            let oversized = UploadManifestFixture(
                requestId: UUID(),
                sha256: String(repeating: "a", count: 64),
                size: ReceiverApplication.maximumUploadSize + 1
            )
            var oversizedBuffer = ByteBufferAllocator().buffer(capacity: 256)
            oversizedBuffer.writeBytes(try JSONEncoder().encode(oversized))
            try await app.test(
                .POST,
                "/api/local-v1/uploads",
                headers: jsonHeaders,
                body: oversizedBuffer
            ) { response in
                XCTAssertEqual(response.status, .payloadTooLarge)
                XCTAssertEqual(response.headers.first(name: "cache-control"), "no-store")
                XCTAssertEqual(response.body.string, "{\"error\":\"too_large\"}")
            }
        }
    }
}

private struct UploadManifestFixture: Encodable {
    let requestId: UUID
    let sha256: String
    let size: Int
}

private func headers(token: String? = nil) -> HTTPHeaders {
    var headers = HTTPHeaders()
    headers.add(name: "Host", value: "127.0.0.1:8080")
    headers.add(name: "Origin", value: "http://127.0.0.1:8080")
    if let token {
        headers.add(name: "Authorization", value: "Bearer \(token)")
    }
    return headers
}

private func lanHeaders(token: String? = nil) -> HTTPHeaders {
    var headers = HTTPHeaders()
    headers.add(name: "Host", value: "localhost")
    if let token { headers.add(name: "Authorization", value: "Bearer \(token)") }
    return headers
}

private func digest(_ data: Data) -> String {
    SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
}

private func withReceiver(
    _ operation: (Application, String) async throws -> Void
) async throws {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("vault-receiver-test-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: root) }

    let webRoot = root.appendingPathComponent("web", isDirectory: true)
    try FileManager.default.createDirectory(at: webRoot, withIntermediateDirectories: true)
    try Data("<!doctype html><title>fixture</title>".utf8)
        .write(to: webRoot.appendingPathComponent("index.html"))

    let store = try VaultStore(root: root.appendingPathComponent("vault", isDirectory: true))
    let token = UUID().uuidString.replacingOccurrences(of: "-", with: "")
        + UUID().uuidString.replacingOccurrences(of: "-", with: "")
    let app = try await ReceiverApplication.make(store: store, token: token, webRoot: webRoot, port: 8080)
    do {
        try await operation(app, token)
    } catch {
        try? await app.asyncShutdown()
        throw error
    }
    try await app.asyncShutdown()
}
