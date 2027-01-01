import Foundation
import NIOCore
import Vapor
import VaultStorage
import XCTVapor
import XCTest
@testable import VaultReceiver

final class AccessPilotTests: XCTestCase {
    func testConfigurationSeparatesOwnerFromTransport() throws {
        var environment = pilotEnvironment(root: URL(fileURLWithPath: "/tmp/vault-test-root"))
        let original = try AccessPilotConfiguration(environment: environment)
        environment["VAULT_PORT"] = "9091"
        environment["VAULT_ACCESS_API_HOST"] = "other-api.example.test"
        let moved = try AccessPilotConfiguration(environment: environment)
        XCTAssertEqual(original.ownerID, moved.ownerID)
        XCTAssertEqual(original.storageRoot, moved.storageRoot)
        environment["VAULT_ACCESS_SUBJECT"] = UUID().uuidString
        let otherIdentity = try AccessPilotConfiguration(environment: environment)
        XCTAssertNotEqual(original.ownerID, otherIdentity.ownerID)
        XCTAssertNotEqual(original.storageRoot, otherIdentity.storageRoot)
        for (key, value) in [
            ("VAULT_PORT", "0"),
            ("VAULT_ACCESS_TEAM_DOMAIN", "team.cloudflareaccess.com.example.test"),
            ("VAULT_ACCESS_WEB_ORIGIN", "https://photos.example.test/path"),
            ("VAULT_MOCK_TOKEN", "legacy-placeholder"),
        ] {
            var invalid = environment
            invalid[key] = value
            XCTAssertThrowsError(try AccessPilotConfiguration(environment: invalid), key)
        }
    }

    func testAccessModeRequiresExactHostOriginAndAuthentication() async throws {
        try await withPilot { pilot, configuration, assertion in
            let app = pilot.app
            let sessionPath = "/api/access-v1/session"
            let valid = accessHeaders(configuration, assertion: assertion)
            try await app.test(.GET, sessionPath, headers: valid) { response in
                XCTAssertEqual(response.status, .ok)
                XCTAssertEqual(response.headers.first(name: "cache-control"), "private, no-store")
                XCTAssertEqual(response.headers.first(name: "vary"), "Origin")
                XCTAssertEqual(response.headers.first(name: "access-control-allow-origin"), configuration.webOrigin)
                XCTAssertEqual(response.headers.first(name: "access-control-allow-credentials"), "true")
                let session = try response.content.decode(SessionResponse.self)
                XCTAssertEqual(session.ownerId, configuration.ownerID)
                XCTAssertEqual(try ReceiverApplication.signingKeyFingerprint(for: session, ownerID: configuration.ownerID), pilot.fingerprint)
            }

            let unauthenticated = accessHeaders(configuration, assertion: nil)
            try await app.test(.GET, sessionPath, headers: unauthenticated) { response in
                XCTAssertEqual(response.status, .unauthorized)
            }
            let otherIdentity = accessHeaders(configuration, assertion: UUID().uuidString)
            try await app.test(.GET, sessionPath, headers: otherIdentity) { response in
                XCTAssertEqual(response.status, .unauthorized)
            }
            var wrongOrigin = valid
            wrongOrigin.replaceOrAdd(name: "Origin", value: "https://preview.example.test")
            try await app.test(.GET, sessionPath, headers: wrongOrigin) { response in
                XCTAssertEqual(response.status, .forbidden)
                XCTAssertNil(response.headers.first(name: "access-control-allow-origin"))
            }
            var wrongHost = valid
            wrongHost.replaceOrAdd(name: "Host", value: "127.0.0.1:8080")
            try await app.test(.GET, sessionPath, headers: wrongHost) { response in
                XCTAssertEqual(response.status, .forbidden)
            }
            var duplicate = valid
            duplicate.add(name: "CF-Access-Jwt-Assertion", value: assertion)
            try await app.test(.GET, sessionPath, headers: duplicate) { response in
                XCTAssertEqual(response.status, .unauthorized)
            }
            var missingPilot = valid
            missingPilot.remove(name: "X-Vault-Pilot")
            try await app.test(.GET, sessionPath, headers: missingPilot) { response in
                XCTAssertEqual(response.status, .forbidden)
            }
            try await app.test(.OPTIONS, sessionPath, headers: unauthenticated) { response in
                XCTAssertEqual(response.status, .forbidden)
            }
            for path in ["/", "/api/local-v1/session"] {
                try await app.test(.GET, path, headers: valid) { response in
                    XCTAssertEqual(response.status, .notFound)
                }
            }
            for path in ["/api/access-v1//session", "/api/access-v1/%73ession"] {
                try await app.test(.GET, path, headers: valid) { response in
                    XCTAssertEqual(response.status, .badRequest)
                }
            }
            let navigation = HTTPHeaders([("Host", configuration.apiHost), ("CF-Access-Jwt-Assertion", assertion)])
            try await app.test(.GET, "/access/login", headers: navigation) { response in
                XCTAssertEqual(response.status, .seeOther)
                XCTAssertEqual(response.headers.first(name: "location"), "\(configuration.webOrigin)/")
                XCTAssertEqual(response.headers.first(name: "cache-control"), "private, no-store")
            }
            try await app.test(.GET, "/access/login?next=https://preview.example.test", headers: navigation) { response in
                XCTAssertEqual(response.status, .badRequest)
                XCTAssertNil(response.headers.first(name: "location"))
            }
        }
    }

    func testAccessPilotOnlyPersistsFixtureBytes() async throws {
        let fixtureURL = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../../../../test/fixtures/photo-import-probe.png").standardizedFileURL
        let fixture = try Data(contentsOf: fixtureURL)
        var changed = fixture
        changed[0] ^= 1
        try await withPilot { pilot, configuration, assertion in
            let app = pilot.app
            let uploads = "/api/access-v1/uploads"
            let valid = accessHeaders(configuration, assertion: assertion)
            var json = valid
            json.add(name: "Content-Type", value: "application/json")
            try await app.test(.POST, uploads, headers: json, body: manifest(changed)) { response in
                XCTAssertEqual(response.status, .unprocessableEntity)
            }
            var created: UploadStatus?
            try await app.test(.POST, uploads, headers: json, body: manifest(fixture)) { response in
                XCTAssertEqual(response.status, .ok)
                created = try response.content.decode(UploadStatus.self)
            }
            let upload = try XCTUnwrap(created)
            let path = "\(uploads)/\(upload.uploadId.uuidString)"
            var bytes = valid
            bytes.add(name: "Content-Type", value: "application/octet-stream")
            try await app.test(.PUT, "\(path)/chunks/0", headers: bytes, body: buffer(changed)) { response in
                XCTAssertEqual(response.status, .unprocessableEntity)
            }
            try await app.test(.GET, path, headers: valid) { response in
                let status = try response.content.decode(UploadStatus.self)
                XCTAssertEqual(status.received, [])
                XCTAssertNil(status.receipt)
            }
            try await app.test(.PUT, "\(path)/chunks/0", headers: bytes, body: buffer(fixture)) { response in
                XCTAssertEqual(response.status, .ok)
                XCTAssertEqual(try response.content.decode(ChunkAck.self).index, 0)
            }
            try await app.test(.POST, "\(path)/commit", headers: valid) { response in
                XCTAssertEqual(response.status, .ok)
                let status = try response.content.decode(UploadStatus.self)
                XCTAssertEqual(status.state, .durable)
                let receipt = try XCTUnwrap(status.receipt)
                let payload = receipt.payload.replacingOccurrences(of: "-", with: "+")
                    .replacingOccurrences(of: "_", with: "/")
                let padded = payload + String(repeating: "=", count: (4 - payload.count % 4) % 4)
                let decoded = try XCTUnwrap(Data(base64Encoded: padded))
                let fields = try XCTUnwrap(JSONSerialization.jsonObject(with: decoded) as? [String: Any])
                XCTAssertEqual(fields["ownerId"] as? String, configuration.ownerID)
            }
        }
    }
}

private func withPilot(
    _ test: ((app: Application, fingerprint: String), AccessPilotConfiguration, String) async throws -> Void
) async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let configuration = try AccessPilotConfiguration(environment: pilotEnvironment(root: root))
    let assertion = UUID().uuidString
    let pilot = try await ReceiverApplication.makeAccessPilot(configuration: configuration) { presented in
        guard presented == assertion else { throw Abort(.unauthorized) }
    }
    do {
        try await test(pilot, configuration, assertion)
    } catch {
        try? await pilot.app.asyncShutdown()
        throw error
    }
    try await pilot.app.asyncShutdown()
}

private func pilotEnvironment(root: URL) -> [String: String] {
    [
        "VAULT_ROOT": root.path,
        "VAULT_PORT": "8080",
        "VAULT_ACCESS_TEAM_DOMAIN": "fixture.cloudflareaccess.com",
        "VAULT_ACCESS_AUDIENCE": String(repeating: "a", count: 64),
        "VAULT_ACCESS_SUBJECT": UUID().uuidString,
        "VAULT_ACCESS_API_HOST": "api.example.test",
        "VAULT_ACCESS_WEB_ORIGIN": "https://photos.example.test",
    ]
}

private func accessHeaders(_ configuration: AccessPilotConfiguration, assertion: String?) -> HTTPHeaders {
    var headers = HTTPHeaders([
        ("Host", configuration.apiHost), ("Origin", configuration.webOrigin), ("X-Vault-Pilot", "1"),
    ])
    if let assertion { headers.add(name: "CF-Access-Jwt-Assertion", value: assertion) }
    return headers
}

private func manifest(_ data: Data) throws -> ByteBuffer {
    let json = try JSONSerialization.data(withJSONObject: [
        "requestId": UUID().uuidString,
        "sha256": AccessPilotConfiguration.digest(data),
        "size": data.count,
    ])
    return buffer(json)
}

private func buffer(_ data: Data) -> ByteBuffer {
    var buffer = ByteBufferAllocator().buffer(capacity: data.count)
    buffer.writeBytes(data)
    return buffer
}
