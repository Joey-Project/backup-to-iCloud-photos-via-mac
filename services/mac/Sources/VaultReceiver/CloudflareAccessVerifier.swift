import Foundation
import JWTKit

#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

protocol CloudflareAccessJWKSLoading: Sendable {
    func load(from url: URL) async throws -> Data
}

enum CloudflareAccessVerificationError: Error {
    case rejected
}

actor CloudflareAccessVerifier {
    private static let maximumAssertionBytes = 16 * 1024
    private static let maximumHeaderBytes = 1024
    private static let maximumJWKSBytes = 64 * 1024
    private static let maximumJWKSKeys = 32
    private static let cacheLifetime: TimeInterval = 5 * 60
    private static let unknownKeyRefreshInterval: TimeInterval = 60
    private static let failedRefreshBackoff: TimeInterval = 15

    private let issuerClaim: String?
    private let certificatesURL: URL?
    private let audience: String
    private let subject: UUID
    private let loader: any CloudflareAccessJWKSLoading
    private let now: @Sendable () -> Date

    private var cachedKeys: CachedRSAKeys?
    private var lastUnknownKeyRefresh: Date?
    private var lastFailedRefresh: Date?
    private var refreshTask: Task<CachedRSAKeys, Error>?

    init(issuer: URL, audience: String, subject: UUID) {
        let configuration = Self.configuration(for: issuer)
        self.issuerClaim = configuration?.issuer
        self.certificatesURL = configuration?.certificatesURL
        self.audience = audience
        self.subject = subject
        self.loader = URLSessionCloudflareAccessJWKSLoader()
        self.now = { Date() }
    }

    init(
        issuer: URL,
        audience: String,
        subject: UUID,
        jwksLoader: any CloudflareAccessJWKSLoading,
        now: @escaping @Sendable () -> Date
    ) {
        let configuration = Self.configuration(for: issuer)
        self.issuerClaim = configuration?.issuer
        self.certificatesURL = configuration?.certificatesURL
        self.audience = audience
        self.subject = subject
        self.loader = jwksLoader
        self.now = now
    }

    func authenticate(_ assertion: String) async throws {
        guard let issuerClaim,
              let certificatesURL,
              Self.isValidAudience(audience),
              assertion.utf8.count <= Self.maximumAssertionBytes else {
            throw CloudflareAccessVerificationError.rejected
        }

        let header = try Self.parseHeader(from: assertion)
        let keyCollection = try await keyCollection(
            for: header.keyIdentifier,
            from: certificatesURL
        )

        do {
            let claims = try await keyCollection.verify(assertion, as: AccessTokenClaims.self)
            try validate(claims, issuer: issuerClaim, at: now())
        } catch {
            throw CloudflareAccessVerificationError.rejected
        }
    }

    private func keyCollection(for identifier: String, from url: URL) async throws -> JWTKeyCollection {
        let instant = now()
        if let cachedKeys,
           instant.timeIntervalSince(cachedKeys.fetchedAt) < Self.cacheLifetime,
           cachedKeys.keys[identifier] != nil {
            return cachedKeys.keyCollection
        }

        if let cachedKeys,
           instant.timeIntervalSince(cachedKeys.fetchedAt) < Self.cacheLifetime {
            if let lastUnknownKeyRefresh,
               instant.timeIntervalSince(lastUnknownKeyRefresh) < Self.unknownKeyRefreshInterval {
                throw CloudflareAccessVerificationError.rejected
            }
            self.lastUnknownKeyRefresh = instant
        }

        let refreshed = try await fetchKeys(from: url, fetchedAt: instant)
        guard refreshed.keys[identifier] != nil else {
            lastUnknownKeyRefresh = instant
            throw CloudflareAccessVerificationError.rejected
        }
        return refreshed.keyCollection
    }

    private func fetchKeys(from url: URL, fetchedAt: Date) async throws -> CachedRSAKeys {
        if let refreshTask {
            do {
                return try await refreshTask.value
            } catch {
                throw CloudflareAccessVerificationError.rejected
            }
        }
        if let lastFailedRefresh,
           fetchedAt.timeIntervalSince(lastFailedRefresh) < Self.failedRefreshBackoff {
            throw CloudflareAccessVerificationError.rejected
        }

        let loader = self.loader
        let task = Task<CachedRSAKeys, Error> {
            let data = try await loader.load(from: url)
            guard data.count <= Self.maximumJWKSBytes else {
                throw CloudflareAccessVerificationError.rejected
            }
            let parsed = try Self.parseJWKS(data)
            let keyCollection = try await JWTKeyCollection().add(jwksJSON: parsed.normalizedJSON)
            return CachedRSAKeys(
                keys: parsed.keys,
                keyCollection: keyCollection,
                fetchedAt: fetchedAt
            )
        }
        refreshTask = task
        do {
            let result = try await task.value
            cachedKeys = result
            lastFailedRefresh = nil
            refreshTask = nil
            return result
        } catch {
            lastFailedRefresh = fetchedAt
            refreshTask = nil
            throw CloudflareAccessVerificationError.rejected
        }
    }

    private func validate(_ claims: AccessTokenClaims, issuer: String, at instant: Date) throws {
        let currentTime = instant.timeIntervalSince1970
        guard claims.issuer == issuer,
              claims.audiences == [audience],
              UUID(uuidString: claims.subject) == subject,
              claims.type == "app",
              claims.expiration.isFinite,
              claims.expiration > currentTime,
              claims.notBefore.map({ $0.isFinite && $0 <= currentTime }) ?? true,
              !claims.email.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw CloudflareAccessVerificationError.rejected
        }
    }

    private static func configuration(for issuer: URL) -> (issuer: String, certificatesURL: URL)? {
        guard let components = URLComponents(url: issuer, resolvingAgainstBaseURL: false),
              components.scheme?.lowercased() == "https",
              let host = components.host,
              !host.isEmpty,
              host.lowercased().hasSuffix(".cloudflareaccess.com"),
              host.split(separator: ".").count >= 3,
              components.user == nil,
              components.password == nil,
              components.query == nil,
              components.fragment == nil,
              components.path.isEmpty || components.path == "/",
              components.port == nil || components.port == 443 else {
            return nil
        }

        var issuerComponents = URLComponents()
        issuerComponents.scheme = "https"
        issuerComponents.host = host.lowercased()
        issuerComponents.port = components.port == 443 ? nil : components.port

        guard let issuerString = issuerComponents.string,
              var certificatesComponents = URLComponents(string: issuerString) else {
            return nil
        }
        certificatesComponents.path = "/cdn-cgi/access/certs"
        guard let certificatesURL = certificatesComponents.url else {
            return nil
        }
        return (issuerString, certificatesURL)
    }

    private static func isValidAudience(_ audience: String) -> Bool {
        let bytes = Array(audience.utf8)
        return (1...512).contains(bytes.count)
            && bytes.allSatisfy { $0 > 0x20 && $0 != 0x7F }
            && audience == audience.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func parseHeader(from assertion: String) throws -> AssertionHeader {
        let segments = assertion.split(separator: ".", omittingEmptySubsequences: false)
        guard segments.count == 3,
              !segments[0].isEmpty,
              !segments[1].isEmpty,
              !segments[2].isEmpty,
              segments[0].utf8.count <= 1400,
              let headerData = decodeBase64URL(String(segments[0])),
              headerData.count <= maximumHeaderBytes,
              let object = try? JSONSerialization.jsonObject(with: headerData),
              let fields = object as? [String: Any],
              Set(fields.keys).isSubset(of: ["alg", "kid", "typ"]),
              fields["alg"] as? String == "RS256",
              let keyIdentifier = fields["kid"] as? String,
              isValidKeyIdentifier(keyIdentifier),
              fields["typ"] == nil || fields["typ"] as? String == "JWT" else {
            throw CloudflareAccessVerificationError.rejected
        }
        return AssertionHeader(keyIdentifier: keyIdentifier)
    }

    private static func parseJWKS(_ data: Data) throws -> ParsedRSAJWKS {
        guard let object = try? JSONSerialization.jsonObject(with: data),
              let document = object as? [String: Any],
              document["keys"] != nil,
              let entries = document["keys"] as? [[String: Any]],
              (1...maximumJWKSKeys).contains(entries.count) else {
            throw CloudflareAccessVerificationError.rejected
        }

        var keys: [String: RSAJWK] = [:]
        for entry in entries {
            guard entry["kty"] as? String == "RSA",
                  entry["alg"] == nil || entry["alg"] as? String == "RS256",
                  entry["use"] == nil || entry["use"] as? String == "sig",
                  entry["key_ops"] == nil || entry["key_ops"] as? [String] == ["verify"],
                  let keyIdentifier = entry["kid"] as? String,
                  isValidKeyIdentifier(keyIdentifier),
                  let modulus = entry["n"] as? String,
                  let exponent = entry["e"] as? String,
                  let modulusBytes = decodeBase64URL(modulus),
                  let exponentBytes = decodeBase64URL(exponent),
                  isValidRSAComponents(modulusBytes, exponentBytes),
                  keys[keyIdentifier] == nil else {
                throw CloudflareAccessVerificationError.rejected
            }
            keys[keyIdentifier] = RSAJWK(
                keyIdentifier: keyIdentifier,
                modulus: modulus,
                exponent: exponent
            )
        }
        let normalizedEntries = keys.values.sorted { $0.keyIdentifier < $1.keyIdentifier }.map { key in
            [
                "kty": "RSA",
                "alg": "RS256",
                "use": "sig",
                "kid": key.keyIdentifier,
                "n": key.modulus,
                "e": key.exponent,
            ]
        }
        let normalizedDocument: [String: Any] = [
            "keys": normalizedEntries,
        ]
        let data = try JSONSerialization.data(withJSONObject: normalizedDocument, options: [.sortedKeys])
        guard let json = String(data: data, encoding: .utf8) else {
            throw CloudflareAccessVerificationError.rejected
        }
        return ParsedRSAJWKS(keys: keys, normalizedJSON: json)
    }

    private static func isValidKeyIdentifier(_ identifier: String) -> Bool {
        let bytes = Array(identifier.utf8)
        return (1...128).contains(bytes.count) && bytes.allSatisfy { byte in
            (48...57).contains(byte)
                || (65...90).contains(byte)
                || (97...122).contains(byte)
                || byte == 45 || byte == 95
        }
    }

    private static func isValidRSAComponents(_ modulus: Data, _ exponent: Data) -> Bool {
        guard let firstModulusByte = modulus.first,
              !modulus.isEmpty,
              modulus.count <= 512,
              exponent == Data([0x01, 0x00, 0x01]),
              firstModulusByte != 0 else {
            return false
        }
        let bitCount = (modulus.count - 1) * 8 + (8 - firstModulusByte.leadingZeroBitCount)
        return (2048...4096).contains(bitCount)
    }

    private static func decodeBase64URL(_ value: String) -> Data? {
        let bytes = Array(value.utf8)
        guard !bytes.isEmpty,
              !value.contains("="),
              bytes.allSatisfy({
                  (65...90).contains($0) || (97...122).contains($0)
                      || (48...57).contains($0) || $0 == 45 || $0 == 95
              }) else {
            return nil
        }

        var base64 = value.replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        let remainder = base64.utf8.count % 4
        guard remainder != 1 else {
            return nil
        }
        if remainder > 0 {
            base64 += String(repeating: "=", count: 4 - remainder)
        }
        guard let data = Data(base64Encoded: base64), encodeBase64URL(data) == value else {
            return nil
        }
        return data
    }

    private static func encodeBase64URL(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}

private struct AssertionHeader {
    let keyIdentifier: String
}

private struct RSAJWK: Sendable {
    let keyIdentifier: String
    let modulus: String
    let exponent: String
}

private struct ParsedRSAJWKS {
    let keys: [String: RSAJWK]
    let normalizedJSON: String
}

private struct CachedRSAKeys: Sendable {
    let keys: [String: RSAJWK]
    let keyCollection: JWTKeyCollection
    let fetchedAt: Date
}

private struct AccessTokenClaims: JWTPayload {
    let issuer: String
    let audiences: [String]
    let subject: String
    let expiration: Double
    let notBefore: Double?
    let email: String
    let type: String

    private enum CodingKeys: String, CodingKey {
        case issuer = "iss"
        case audiences = "aud"
        case subject = "sub"
        case expiration = "exp"
        case notBefore = "nbf"
        case email
        case type
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        issuer = try container.decode(String.self, forKey: .issuer)
        audiences = try container.decode([String].self, forKey: .audiences)
        subject = try container.decode(String.self, forKey: .subject)
        expiration = try container.decode(Double.self, forKey: .expiration)
        if container.contains(.notBefore) {
            notBefore = try container.decode(Double.self, forKey: .notBefore)
        } else {
            notBefore = nil
        }
        email = try container.decode(String.self, forKey: .email)
        type = try container.decode(String.self, forKey: .type)
    }

    func verify(using _: some JWTAlgorithm) async throws {}
}

private struct URLSessionCloudflareAccessJWKSLoader: CloudflareAccessJWKSLoading {
    private static let maximumResponseBytes = 64 * 1024

    func load(from url: URL) async throws -> Data {
        guard url.scheme?.lowercased() == "https",
              url.host != nil,
              url.path == "/cdn-cgi/access/certs",
              url.query == nil,
              url.user == nil,
              url.password == nil else {
            throw CloudflareAccessVerificationError.rejected
        }

        let configuration = URLSessionConfiguration.ephemeral
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.urlCache = nil
        configuration.httpCookieAcceptPolicy = .never
        configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil
        configuration.timeoutIntervalForRequest = 8
        configuration.timeoutIntervalForResource = 12
        configuration.httpMaximumConnectionsPerHost = 2

        let session = URLSession(configuration: configuration)
        let redirectBlocker = RedirectBlockingURLSessionDelegate()
        defer {
            session.invalidateAndCancel()
        }

        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 8)
        request.httpMethod = "GET"
        request.setValue("application/json", forHTTPHeaderField: "Accept")

        let (bytes, response) = try await session.bytes(for: request, delegate: redirectBlocker)
        guard let response = response as? HTTPURLResponse,
              response.statusCode == 200,
              response.url == url,
              response.expectedContentLength <= Int64(Self.maximumResponseBytes) else {
            throw CloudflareAccessVerificationError.rejected
        }

        var data = Data()
        data.reserveCapacity(min(Self.maximumResponseBytes, max(0, Int(response.expectedContentLength))))
        for try await byte in bytes {
            guard data.count < Self.maximumResponseBytes else {
                throw CloudflareAccessVerificationError.rejected
            }
            data.append(byte)
        }
        return data
    }
}

private final class RedirectBlockingURLSessionDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(
        _: URLSession,
        task _: URLSessionTask,
        willPerformHTTPRedirection _: HTTPURLResponse,
        newRequest _: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}
