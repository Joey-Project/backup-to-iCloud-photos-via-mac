import Foundation
import Vapor
import VaultStorage

public enum ReceiverApplication {
    public static let apiPrefix = "/api/local-v1"
    public static let lanAPIPrefix = "/api/lan-v1"
    public static let chunkLimit = 4 * 1024 * 1024
    public static let maximumUploadSize = 512 * 1024 * 1024
    private static let accessFixtureSize = 475
    private static let accessFixtureDigest = "d5a71e8d89040b8861be4ccb7e224beaafbc691a8b0920176a39018dd471d70f"

    public static func make(
        store: VaultStore,
        token: String,
        webRoot: URL,
        port: Int
    ) async throws -> Application {
        guard isValidToken(token), (0...65_535).contains(port) else {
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

        let app = try await makeServer(port: port)
        app.middleware.use(
            ReceiverMiddleware(configuredPort: port, token: token),
            at: .end
        )
        app.middleware.use(
            FileMiddleware(publicDirectory: resolvedWebRoot.path, defaultFile: "index.html"),
            at: .end
        )
        registerUploadRoutes(app.grouped("api", "local-v1"), store: store, fixtureOnly: false)
        return app
    }

    public static func makeLAN(store: VaultStore, token: String, port: Int) async throws -> Application {
        guard isValidToken(token), (1...65_535).contains(port) else {
            throw ReceiverConfigurationError.invalidConfiguration
        }
        let app = try await makeServer(port: port)
        app.middleware.use(LANReceiverMiddleware(port: port, token: token), at: .end)
        registerUploadRoutes(app.grouped("api", "lan-v1"), store: store, fixtureOnly: false)
        return app
    }

    static func makeAccessPilot(
        configuration: AccessPilotConfiguration,
        authenticate: @escaping @Sendable (String) async throws -> Void
    ) async throws -> (app: Application, fingerprint: String) {
        let store = try VaultStore(root: configuration.storageRoot, ownerID: configuration.ownerID)
        let fingerprint = try signingKeyFingerprint(for: await store.session(), ownerID: configuration.ownerID)
        let app = try await makeServer(port: configuration.port)
        app.middleware.use(AccessPilotMiddleware(configuration: configuration, authenticate: authenticate), at: .end)
        app.get("access", "login") { _ in
            Response(status: .seeOther, headers: ["Location": "\(configuration.webOrigin)/"])
        }
        registerUploadRoutes(app.grouped("api", "access-v1"), store: store, fixtureOnly: true)
        return (app, fingerprint)
    }

    private static func makeServer(port: Int) async throws -> Application {
        let app = try await Application.make(.production)
        app.logger.logLevel = .critical
        app.routes.defaultMaxBodySize = "16kb"
        app.http.server.configuration.hostname = "127.0.0.1"
        app.http.server.configuration.port = port
        app.http.server.configuration.backlog = 16
        app.http.server.configuration.supportPipelining = false
        app.http.server.configuration.requestDecompression = .disabled
        app.http.server.configuration.idleTimeout = .seconds(30)
        return app
    }

    private static func registerUploadRoutes(_ api: any RoutesBuilder, store: VaultStore, fixtureOnly: Bool) {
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
            if fixtureOnly, manifest.size != accessFixtureSize || manifest.sha256 != accessFixtureDigest {
                throw Abort(.unprocessableEntity)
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
            // One extra byte accepts the exact limit and still rejects larger bodies.
            body: .collect(maxSize: ByteCount(value: (fixtureOnly ? accessFixtureSize : chunkLimit) + 1))
        ) { request async throws -> Response in
            guard let uploadID = uploadID(from: request),
                  let index = chunkIndex(from: request),
                  let body = request.body.data else {
                throw Abort(.badRequest)
            }
            guard hasMediaType("application/octet-stream", request: request) else {
                throw Abort(.badRequest)
            }

            let data = body.getData(at: body.readerIndex, length: body.readableBytes) ?? Data()
            if fixtureOnly, index != 0 || data.count != accessFixtureSize
                || AccessPilotConfiguration.digest(data) != accessFixtureDigest {
                throw Abort(.unprocessableEntity)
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
    }

    public static func signingKeyFingerprint(for session: SessionResponse, ownerID: String = "local-fixture") throws -> String {
        guard session.ownerId == ownerID,
              let bytes = decodeBase64URL(session.publicKey),
              bytes.count == 65,
              bytes.first == 0x04 else {
            throw ReceiverConfigurationError.invalidSigningKey
        }
        return AccessPilotConfiguration.digest(bytes)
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
    private let configuredPort: Int
    private let token: String
    private let gate = RequestGate(limit: 8)

    init(configuredPort: Int, token: String) {
        self.configuredPort = configuredPort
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
            await gate.release()
            return response
        } catch {
            await gate.release()
            return errorResponse(for: error)
        }
    }

    private func policyRejection(for request: Request) -> Response? {
        let port = configuredPort == 0 ? request.application.http.server.shared.localAddress?.port : configuredPort
        guard let port, port > 0 else {
            return errorResponse(code: "invalid_origin", status: 403)
        }
        let expectedHost = "127.0.0.1:\(port)"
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

private struct LANReceiverMiddleware: AsyncMiddleware {
    let port: Int
    let token: String
    private let gate = RequestGate(limit: 8)

    func respond(to request: Request, chainingTo next: any AsyncResponder) async throws -> Response {
        guard await gate.acquire() else {
            return lanErrorResponse(code: "service_busy", status: 503)
        }
        let response: Response
        if let rejected = rejection(for: request) {
            response = rejected
        } else {
            do {
                response = try await next.respond(to: request)
            } catch {
                response = errorResponse(for: error)
            }
        }
        await gate.release()
        response.headers.replaceOrAdd(name: "Cache-Control", value: "no-store")
        return response
    }

    private func rejection(for request: Request) -> Response? {
        let hosts = request.headers[canonicalForm: "host"]
        guard hosts.count == 1, hosts[0] == "127.0.0.1:\(port)" else {
            return lanErrorResponse(code: "invalid_origin", status: 403)
        }
        guard request.headers[canonicalForm: "origin"].isEmpty else {
            return lanErrorResponse(code: "invalid_origin", status: 403)
        }
        for header in request.headers {
            let name = header.name.lowercased()
            if name == "forwarded" || name == "via" || name == "x-real-ip"
                || name == "x-client-ip" || name == "true-client-ip" || name == "remote-user"
                || name.hasPrefix("cf-") || name.hasPrefix("x-forwarded-")
                || name.hasPrefix("x-auth-request-") || name.hasPrefix("x-original-")
                || name.hasPrefix("x-remote-") {
                return lanErrorResponse(code: "invalid_origin", status: 403)
            }
        }
        let path = request.url.path
        let components = path.split(separator: "/").map(String.init)
        guard path == "/" + components.joined(separator: "/"), request.url.query == nil,
              components.starts(with: ["api", "lan-v1"]) else {
            return lanErrorResponse(code: "not_found", status: 404)
        }
        let suffix = Array(components.dropFirst(2))
        let allowed = (request.method == .GET && suffix == ["session"])
            || (request.method == .POST && suffix == ["uploads"])
            || (request.method == .GET && suffix.count == 2 && suffix[0] == "uploads")
            || (request.method == .POST && suffix.count == 3 && suffix[0] == "uploads" && suffix[2] == "commit")
            || (request.method == .PUT && suffix.count == 4 && suffix[0] == "uploads" && suffix[2] == "chunks")
        guard allowed else { return lanErrorResponse(code: "not_found", status: 404) }
        guard hasValidBearer(request) else { return lanErrorResponse(code: "unauthorized", status: 401) }
        return nil
    }

    private func hasValidBearer(_ request: Request) -> Bool {
        let values = request.headers[canonicalForm: "authorization"]
        guard values.count == 1, values[0].hasPrefix("Bearer ") else { return false }
        let presented = Array(values[0].dropFirst("Bearer ".count).utf8)
        let expected = Array(token.utf8)
        var difference = presented.count ^ expected.count
        for index in 0..<max(presented.count, expected.count) {
            let a = index < presented.count ? presented[index] : 0
            let b = index < expected.count ? expected[index] : 0
            difference |= Int(a ^ b)
        }
        return difference == 0
    }
}

private func lanErrorResponse(code: String, status: Int) -> Response {
    let response = errorResponse(code: code, status: status)
    response.headers.replaceOrAdd(name: "Cache-Control", value: "no-store")
    return response
}

private struct AccessPilotMiddleware: AsyncMiddleware {
    let configuration: AccessPilotConfiguration
    let authenticate: @Sendable (String) async throws -> Void
    private let gate = RequestGate(limit: 8)

    func respond(to request: Request, chainingTo next: any AsyncResponder) async throws -> Response {
        let origins = request.headers[canonicalForm: "origin"]
        let trustedOrigin = origins.count == 1 && origins[0] == configuration.webOrigin
        let response: Response
        if await gate.acquire() {
            response = await authorizedResponse(to: request, chainingTo: next, trustedOrigin: trustedOrigin)
            await gate.release()
        } else {
            response = errorResponse(code: "service_busy", status: 503)
        }
        response.headers.replaceOrAdd(name: "Cache-Control", value: "private, no-store")
        response.headers.replaceOrAdd(name: "Vary", value: "Origin")
        response.headers.replaceOrAdd(name: "Referrer-Policy", value: "no-referrer")
        if trustedOrigin {
            response.headers.replaceOrAdd(name: "Access-Control-Allow-Origin", value: configuration.webOrigin)
            response.headers.replaceOrAdd(name: "Access-Control-Allow-Credentials", value: "true")
        }
        return response
    }

    private func authorizedResponse(
        to request: Request,
        chainingTo next: any AsyncResponder,
        trustedOrigin: Bool
    ) async -> Response {
        let hosts = request.headers[canonicalForm: "host"]
        guard hosts.count == 1, hosts[0] == configuration.apiHost else {
            return errorResponse(code: "invalid_origin", status: 403)
        }
        let path = request.url.path
        let isLogin = path == "/access/login" && request.method == .GET
        guard isLogin || path.hasPrefix("/api/access-v1/") else {
            return errorResponse(code: "not_found", status: 404)
        }
        let components = path.split(separator: "/")
        guard path == "/" + components.joined(separator: "/"), !path.contains("%"),
              !components.contains("."), !components.contains(".."), request.url.query == nil else {
            return errorResponse(code: "invalid_input", status: 400)
        }
        if isLogin {
            guard request.headers[canonicalForm: "origin"].isEmpty || trustedOrigin else {
                return errorResponse(code: "invalid_origin", status: 403)
            }
        } else {
            // Access answers preflight at the edge. Only actual API requests enter here.
            let pilotValues = request.headers[canonicalForm: "x-vault-pilot"]
            guard trustedOrigin, pilotValues.count == 1, pilotValues.first == "1",
                  request.method == .GET || request.method == .POST || request.method == .PUT else {
                return errorResponse(code: "invalid_origin", status: 403)
            }
        }
        let assertions = request.headers[canonicalForm: "cf-access-jwt-assertion"]
        guard assertions.count == 1, let assertion = assertions.first,
              request.headers[canonicalForm: "authorization"].isEmpty else {
            return errorResponse(code: "unauthorized", status: 401)
        }
        do {
            try await authenticate(String(assertion))
        } catch {
            return errorResponse(code: "unauthorized", status: 401)
        }
        do {
            return try await next.respond(to: request)
        } catch {
            return errorResponse(for: error)
        }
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
