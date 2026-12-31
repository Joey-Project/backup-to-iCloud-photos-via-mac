import CryptoKit
import Foundation
import Vapor
import VaultStorage

public enum ReceiverApplication {
    public static let apiPrefix = "/api/local-v1"
    public static let chunkLimit = 4 * 1024 * 1024
    public static let maximumUploadSize = 512 * 1024 * 1024

    public static func make(
        store: VaultStore,
        token: String,
        webRoot: URL,
        port: Int
    ) async throws -> Application {
        guard isValidToken(token), (1...65_535).contains(port) else {
            throw ReceiverConfigurationError.invalidConfiguration
        }

        let resolvedWebRoot = webRoot.resolvingSymlinksInPath().standardizedFileURL
        var isDirectory = ObjCBool(false)
        guard FileManager.default.fileExists(atPath: resolvedWebRoot.path, isDirectory: &isDirectory),
              isDirectory.boolValue,
              FileManager.default.fileExists(
                  atPath: resolvedWebRoot.appendingPathComponent("index.html").path
              ) else {
            throw ReceiverConfigurationError.invalidWebRoot
        }

        let app = try await Application.make(.production)
        app.logger.logLevel = .critical
        app.routes.defaultMaxBodySize = "16kb"
        app.http.server.configuration.hostname = "127.0.0.1"
        app.http.server.configuration.port = port
        app.http.server.configuration.backlog = 16
        app.http.server.configuration.supportPipelining = false
        app.http.server.configuration.requestDecompression = .disabled
        app.http.server.configuration.idleTimeout = .seconds(30)

        app.middleware.use(
            ReceiverMiddleware(expectedHost: "127.0.0.1:\(port)", token: token),
            at: .end
        )
        app.middleware.use(
            FileMiddleware(publicDirectory: resolvedWebRoot.path, defaultFile: "index.html"),
            at: .end
        )

        let api = app.grouped("api", "local-v1")
        api.get("session") { _ async throws -> Response in
            try jsonResponse(await store.session())
        }

        api.on(.POST, ["uploads"], body: .collect(maxSize: "16kb")) { request async throws -> Response in
            guard hasMediaType("application/json", request: request) else {
                throw Abort(.badRequest)
            }
            let body = try requestBodyData(request)
            let manifest = try decodeManifest(body)
            guard manifest.size <= maximumUploadSize else {
                throw StorageError.tooLarge
            }
            guard manifest.size > 0, isLowercaseSHA256(manifest.sha256) else {
                throw StorageError.invalidInput
            }
            return try jsonResponse(
                await store.create(
                    requestId: manifest.requestId,
                    sha256: manifest.sha256,
                    size: manifest.size
                )
            )
        }

        api.on(
            .PUT,
            ["uploads", ":uploadId", "chunks", ":index"],
            // Vapor rejects a body whose accumulated size reaches the limit.
            // One extra byte accepts an exact 4 MiB chunk and still rejects larger bodies.
            body: .collect(maxSize: ByteCount(value: chunkLimit + 1))
        ) { request async throws -> Response in
            guard let uploadID = uploadID(from: request),
                  let index = chunkIndex(from: request),
                  let body = request.body.data else {
                throw Abort(.badRequest)
            }
            guard hasMediaType("application/octet-stream", request: request) else {
                throw Abort(.badRequest)
            }

            let current = try await store.status(uploadID: uploadID)
            let chunkCount = (current.size + current.chunkSize - 1) / current.chunkSize
            guard index < chunkCount else {
                throw Abort(.badRequest)
            }
            let offset = index * current.chunkSize
            let expectedSize = min(current.chunkSize, current.size - offset)
            let data = body.getData(at: body.readerIndex, length: body.readableBytes) ?? Data()
            guard data.count == expectedSize else {
                throw StorageError.integrityFailure
            }

            return try jsonResponse(
                await store.putChunk(uploadID: uploadID, index: index, data: data)
            )
        }

        api.get("uploads", ":uploadId") { request async throws -> Response in
            guard let uploadID = uploadID(from: request) else {
                throw Abort(.badRequest)
            }
            return try jsonResponse(await store.status(uploadID: uploadID))
        }

        api.on(
            .POST,
            ["uploads", ":uploadId", "commit"],
            body: .collect(maxSize: 0)
        ) { request async throws -> Response in
            guard let uploadID = uploadID(from: request) else {
                throw Abort(.badRequest)
            }
            return try jsonResponse(await store.commit(uploadID: uploadID))
        }

        return app
    }

    public static func signingKeyFingerprint(for session: SessionResponse) throws -> String {
        guard session.ownerId == "local-fixture",
              let bytes = decodeBase64URL(session.publicKey),
              bytes.count == 65,
              bytes.first == 0x04 else {
            throw ReceiverConfigurationError.invalidSigningKey
        }
        return SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
    }

    private static func requestBodyData(_ request: Request) throws -> Data {
        guard let body = request.body.data else {
            throw Abort(.badRequest)
        }
        return body.getData(at: body.readerIndex, length: body.readableBytes) ?? Data()
    }

    private static func decodeManifest(_ data: Data) throws -> UploadManifest {
        guard let object = try? JSONSerialization.jsonObject(with: data),
              let dictionary = object as? [String: Any],
              Set(dictionary.keys) == Set(["requestId", "sha256", "size"]) else {
            throw Abort(.badRequest)
        }
        do {
            return try JSONDecoder().decode(UploadManifest.self, from: data)
        } catch {
            throw Abort(.badRequest)
        }
    }

    private static func uploadID(from request: Request) -> UUID? {
        guard let raw = request.parameters.get("uploadId") else {
            return nil
        }
        return UUID(uuidString: raw)
    }

    private static func chunkIndex(from request: Request) -> Int? {
        guard let raw = request.parameters.get("index"),
              !raw.isEmpty,
              raw.utf8.allSatisfy({ (48...57).contains($0) }),
              let value = Int(raw),
              String(value) == raw else {
            return nil
        }
        return value
    }

    private static func hasMediaType(_ expected: String, request: Request) -> Bool {
        guard let value = request.headers.first(name: "content-type") else {
            return false
        }
        let mediaType = value.split(separator: ";", maxSplits: 1, omittingEmptySubsequences: false)
            .first?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        return mediaType == expected
    }

    private static func isLowercaseSHA256(_ value: String) -> Bool {
        value.utf8.count == 64 && value.utf8.allSatisfy {
            (48...57).contains($0) || (97...102).contains($0)
        }
    }

    private static func isValidToken(_ token: String) -> Bool {
        let bytes = Array(token.utf8)
        guard (32...256).contains(bytes.count) else {
            return false
        }
        return bytes.allSatisfy {
            (48...57).contains($0)
                || (65...90).contains($0)
                || (97...122).contains($0)
                || [45, 46, 95, 126].contains($0)
        }
    }

    private static func decodeBase64URL(_ value: String) -> Data? {
        guard !value.isEmpty,
              !value.contains("="),
              value.utf8.allSatisfy({
                  (65...90).contains($0) || (97...122).contains($0)
                      || (48...57).contains($0) || $0 == 45 || $0 == 95
              }) else {
            return nil
        }
        var base64 = value.replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        let remainder = base64.count % 4
        guard remainder != 1 else {
            return nil
        }
        if remainder > 0 {
            base64 += String(repeating: "=", count: 4 - remainder)
        }
        return Data(base64Encoded: base64)
    }
}

private struct UploadManifest: Decodable {
    let requestId: UUID
    let sha256: String
    let size: Int
}

private enum ReceiverConfigurationError: Error {
    case invalidConfiguration
    case invalidWebRoot
    case invalidSigningKey
}

private actor RequestGate {
    private let limit: Int
    private var active = 0

    init(limit: Int) {
        self.limit = limit
    }

    func acquire() -> Bool {
        guard active < limit else {
            return false
        }
        active += 1
        return true
    }

    func release() {
        active = max(0, active - 1)
    }
}

private struct ReceiverMiddleware: AsyncMiddleware {
    private let expectedHost: String
    private let token: String
    private let gate = RequestGate(limit: 8)

    init(expectedHost: String, token: String) {
        self.expectedHost = expectedHost
        self.token = token
    }

    func respond(to request: Request, chainingTo next: any AsyncResponder) async throws -> Response {
        guard await gate.acquire() else {
            return errorResponse(code: "service_busy", status: 503)
        }

        if let rejection = policyRejection(for: request) {
            await gate.release()
            return rejection
        }

        do {
            let response = try await next.respond(to: request)
            response.headers.replaceOrAdd(name: "Cache-Control", value: "no-store")
            await gate.release()
            return response
        } catch {
            await gate.release()
            return errorResponse(for: error)
        }
    }

    private func policyRejection(for request: Request) -> Response? {
        let hostValues = request.headers[canonicalForm: "host"]
        guard hostValues.count == 1, hostValues[0] == expectedHost else {
            return errorResponse(code: "invalid_origin", status: 403)
        }

        for header in request.headers {
            let name = header.name.lowercased()
            if name == "forwarded" || name == "via" || name == "x-real-ip"
                || name == "x-client-ip" || name == "true-client-ip"
                || name == "remote-user" || name.hasPrefix("cf-")
                || name.hasPrefix("x-forwarded-") || name.hasPrefix("x-auth-request-")
                || name.hasPrefix("x-original-") || name.hasPrefix("x-remote-") {
                return errorResponse(code: "invalid_origin", status: 403)
            }
        }

        let origins = request.headers[canonicalForm: "origin"]
        guard origins.count <= 1 else {
            return errorResponse(code: "invalid_origin", status: 403)
        }
        if let origin = origins.first, origin != "http://\(expectedHost)" {
            return errorResponse(code: "invalid_origin", status: 403)
        }

        let path = request.url.path
        let pathComponents = path.split(separator: "/").map(String.init)
        let isAPIRequest = pathComponents.starts(with: ["api", "local-v1"])
        if isAPIRequest {
            guard hasValidBearer(request) else {
                return errorResponse(code: "unauthorized", status: 401)
            }
            let canonicalPath = "/" + pathComponents.joined(separator: "/")
            guard path == canonicalPath else {
                return errorResponse(code: "invalid_input", status: 400)
            }
        }
        return nil
    }

    private func hasValidBearer(_ request: Request) -> Bool {
        let values = request.headers[canonicalForm: "authorization"]
        guard values.count == 1, values[0].hasPrefix("Bearer ") else {
            return false
        }
        let presented = String(values[0].dropFirst("Bearer ".count))
        let left = Array(presented.utf8)
        let right = Array(token.utf8)
        var difference = left.count ^ right.count
        for index in 0..<max(left.count, right.count) {
            let a = index < left.count ? left[index] : 0
            let b = index < right.count ? right[index] : 0
            difference |= Int(a ^ b)
        }
        return difference == 0
    }
}

private func jsonResponse<Value: Encodable>(
    _ value: Value,
    status: Int = 200
) throws -> Response {
    let data = try JSONEncoder().encode(value)
    var headers = HTTPHeaders()
    headers.contentType = .json
    headers.replaceOrAdd(name: "Cache-Control", value: "no-store")
    return Response(
        status: HTTPResponseStatus(statusCode: status),
        headers: headers,
        body: .init(data: data)
    )
}

private func errorResponse(for error: Error) -> Response {
    if let storageError = error as? StorageError {
        return errorResponse(code: storageError.code, status: storageError.httpStatus)
    }
    if let abort = error as? AbortError {
        return errorResponse(for: abort.status)
    }
    return errorResponse(code: "internal_error", status: 500)
}

private func errorResponse(for status: HTTPResponseStatus) -> Response {
    let code: String
    switch status.code {
    case 400: code = "invalid_input"
    case 401: code = "unauthorized"
    case 403: code = "invalid_origin"
    case 404: code = "not_found"
    case 409: code = "conflict"
    case 413: code = "request_too_large"
    case 422: code = "invalid_content"
    case 507: code = "insufficient_space"
    case 503: code = "storage_unavailable"
    default: code = "internal_error"
    }
    return errorResponse(code: code, status: Int(status.code))
}

private func errorResponse(code: String, status: Int) -> Response {
    let data = Data("{\"error\":\"\(code)\"}".utf8)
    var headers = HTTPHeaders()
    headers.contentType = .json
    headers.replaceOrAdd(name: "Cache-Control", value: "no-store")
    return Response(
        status: HTTPResponseStatus(statusCode: status),
        headers: headers,
        body: .init(data: data)
    )
}
