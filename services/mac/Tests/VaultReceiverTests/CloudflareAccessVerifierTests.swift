import Foundation
import JWTKit
import Security
import XCTest
@testable import VaultReceiver

final class CloudflareAccessVerifierTests: XCTestCase {
    private let issuer = URL(string: "https://team.cloudflareaccess.com")!
    private let audience = "phase-one-access-application"
    private let subject = UUID(uuidString: "00000000-0000-4000-8000-000000000001")!
    private let fixedDate = Date(timeIntervalSince1970: 2_000_000_000)

    func testAcceptsValidAssertionAndCachesJWKSWithCloudflareCertificateMetadata() async throws {
        let key = try TestRSAKeyPair(keyIdentifier: "key-one")
        let loader = TestJWKSLoader(responses: [try key.jwks(publicCertificateMetadata: true)])
        let verifier = makeVerifier(loader: loader)
        let token = try key.token(claims: validClaims())

        try await verifier.authenticate(token)
        try await verifier.authenticate(token)

        let requestCount = await loader.requestCount()
        let requestedURLs = await loader.requestedURLs()
        XCTAssertEqual(requestCount, 1)
        XCTAssertEqual(requestedURLs, [URL(string: "https://team.cloudflareaccess.com/cdn-cgi/access/certs")!])
    }

    func testRejectsUnsupportedAlgorithmAndTokenSpecifiedKeySourceBeforeFetching() async throws {
        let key = try TestRSAKeyPair(keyIdentifier: "key-one")
        let loader = TestJWKSLoader(responses: [try key.jwks()])
        let verifier = makeVerifier(loader: loader)
        let claims = validClaims()
        let wrongAlgorithm = try key.token(claims: claims, algorithm: "HS256")
        let keyURLHeader = try key.token(claims: claims, additionalHeader: ["jku": "https://attacker.invalid/keys"])

        await assertRejected(verifier, token: wrongAlgorithm)
        await assertRejected(verifier, token: keyURLHeader)
        let requestCount = await loader.requestCount()
        XCTAssertEqual(requestCount, 0)
    }

    func testRejectsInvalidSignatureEvenWhenKeyIdentifierIsKnown() async throws {
        let publishedKey = try TestRSAKeyPair(keyIdentifier: "shared-kid")
        let signingKey = try TestRSAKeyPair(keyIdentifier: "shared-kid")
        let loader = TestJWKSLoader(responses: [try publishedKey.jwks()])
        let verifier = makeVerifier(loader: loader)
        let token = try signingKey.token(claims: validClaims())

        await assertRejected(verifier, token: token)
    }

    func testRequiresExactIssuerAudienceSubjectAndAppTokenType() async throws {
        let key = try TestRSAKeyPair(keyIdentifier: "key-one")
        let loader = TestJWKSLoader(responses: [try key.jwks()])
        let verifier = makeVerifier(loader: loader)

        var claims = validClaims()
        claims["iss"] = "https://other.cloudflareaccess.com"
        await assertRejected(verifier, token: try key.token(claims: claims))

        claims = validClaims()
        claims["aud"] = ["another-application"]
        await assertRejected(verifier, token: try key.token(claims: claims))

        claims = validClaims()
        claims["aud"] = [audience, "another-application"]
        await assertRejected(verifier, token: try key.token(claims: claims))

        claims = validClaims()
        claims["sub"] = UUID().uuidString
        await assertRejected(verifier, token: try key.token(claims: claims))

        claims = validClaims()
        claims["type"] = "org"
        await assertRejected(verifier, token: try key.token(claims: claims))

        claims = validClaims()
        claims["email"] = " \n\t "
        await assertRejected(verifier, token: try key.token(claims: claims))
    }

    func testRequiresNumericDatesAndRejectsExpiredOrNotYetValidAssertions() async throws {
        let key = try TestRSAKeyPair(keyIdentifier: "key-one")
        let loader = TestJWKSLoader(responses: [try key.jwks()])
        let verifier = makeVerifier(loader: loader)

        var claims = validClaims()
        claims["exp"] = fixedDate.timeIntervalSince1970
        await assertRejected(verifier, token: try key.token(claims: claims))

        claims = validClaims()
        claims["nbf"] = fixedDate.timeIntervalSince1970 + 1
        await assertRejected(verifier, token: try key.token(claims: claims))

        claims = validClaims()
        claims["nbf"] = "later"
        await assertRejected(verifier, token: try key.token(claims: claims))

        claims = validClaims()
        claims["aud"] = audience
        await assertRejected(verifier, token: try key.token(claims: claims))
    }

    func testRefreshesOnceForRotatedKeyAndUsesOnlyFixedCertificateEndpoint() async throws {
        let oldKey = try TestRSAKeyPair(keyIdentifier: "key-old")
        let newKey = try TestRSAKeyPair(keyIdentifier: "key-new")
        let loader = TestJWKSLoader(responses: [try oldKey.jwks(), try newKey.jwks()])
        let verifier = makeVerifier(loader: loader)

        try await verifier.authenticate(try oldKey.token(claims: validClaims()))
        try await verifier.authenticate(try newKey.token(claims: validClaims()))

        let requestCount = await loader.requestCount()
        let requestedURLs = await loader.requestedURLs()
        XCTAssertEqual(requestCount, 2)
        XCTAssertEqual(
            requestedURLs,
            [
                URL(string: "https://team.cloudflareaccess.com/cdn-cgi/access/certs")!,
                URL(string: "https://team.cloudflareaccess.com/cdn-cgi/access/certs")!,
            ]
        )
    }

    func testUnknownKeyRequestsAreThrottledAfterOneRefresh() async throws {
        let currentKey = try TestRSAKeyPair(keyIdentifier: "key-current")
        let unknownKey = try TestRSAKeyPair(keyIdentifier: "key-unknown")
        let loader = TestJWKSLoader(responses: [try currentKey.jwks(), try currentKey.jwks()])
        let verifier = makeVerifier(loader: loader)

        try await verifier.authenticate(try currentKey.token(claims: validClaims()))
        let unknownToken = try unknownKey.token(claims: validClaims())
        await assertRejected(verifier, token: unknownToken)
        await assertRejected(verifier, token: unknownToken)

        let requestCount = await loader.requestCount()
        XCTAssertEqual(requestCount, 2)
    }

    func testConcurrentColdUnknownKeyRequestsShareOneJWKSFetch() async throws {
        let signingKey = try TestRSAKeyPair(keyIdentifier: "unknown-key")
        let loader = TestJWKSLoader(responses: [try TestRSAKeyPair(keyIdentifier: "published-key").jwks()], delayNanoseconds: 20_000_000)
        let verifier = makeVerifier(loader: loader)
        let token = try signingKey.token(claims: validClaims())

        let allRejected = await withTaskGroup(of: Bool.self, returning: Bool.self) { group in
            for _ in 0..<8 {
                group.addTask {
                    do {
                        try await verifier.authenticate(token)
                        return false
                    } catch {
                        return true
                    }
                }
            }
            var rejectedCount = 0
            for await rejected in group where rejected {
                rejectedCount += 1
            }
            return rejectedCount == 8
        }

        XCTAssertTrue(allRejected)
        let requestCount = await loader.requestCount()
        XCTAssertEqual(requestCount, 1)
    }

    func testRejectsNonRSADuplicateAndWeakJWKSKeys() async throws {
        let key = try TestRSAKeyPair(keyIdentifier: "key-one")
        let token = try key.token(claims: validClaims())

        let ecJWKS = Data(#"{"keys":[{"kty":"EC","kid":"key-one","alg":"RS256","use":"sig","n":"AA","e":"AQAB"}]}"#.utf8)
        await assertRejected(makeVerifier(loader: TestJWKSLoader(responses: [ecJWKS])), token: token)

        let duplicateKeyJWKS = try key.jwks(duplicateKeyIdentifier: true)
        await assertRejected(makeVerifier(loader: TestJWKSLoader(responses: [duplicateKeyJWKS])), token: token)

        let weakKeyJWKS = Data(#"{"keys":[{"kty":"RSA","kid":"key-one","alg":"RS256","use":"sig","n":"AQAB","e":"AQAB"}]}"#.utf8)
        await assertRejected(makeVerifier(loader: TestJWKSLoader(responses: [weakKeyJWKS])), token: token)
    }

    func testRejectsIssuerOutsideCloudflareTeamHost() async throws {
        let key = try TestRSAKeyPair(keyIdentifier: "key-one")
        let loader = TestJWKSLoader(responses: [try key.jwks()])
        let instant = fixedDate
        let verifier = CloudflareAccessVerifier(
            issuer: URL(string: "https://identity.example.test")!,
            audience: audience,
            subject: subject,
            jwksLoader: loader,
            now: { instant }
        )

        await assertRejected(verifier, token: try key.token(claims: validClaims()))
        let requestCount = await loader.requestCount()
        XCTAssertEqual(requestCount, 0)
    }

    private func makeVerifier(loader: TestJWKSLoader) -> CloudflareAccessVerifier {
        let instant = fixedDate
        return CloudflareAccessVerifier(
            issuer: issuer,
            audience: audience,
            subject: subject,
            jwksLoader: loader,
            now: { instant }
        )
    }

    private func validClaims() -> [String: Any] {
        [
            "iss": issuer.absoluteString,
            "aud": [audience],
            "sub": subject.uuidString,
            "exp": fixedDate.timeIntervalSince1970 + 600,
            "email": "operator@example.test",
            "type": "app",
        ]
    }

    private func assertRejected(
        _ verifier: CloudflareAccessVerifier,
        token: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        do {
            try await verifier.authenticate(token)
            XCTFail("Expected the Access assertion to be rejected", file: file, line: line)
        } catch is CloudflareAccessVerificationError {
            // All external failures intentionally share one sanitized error.
        } catch {
            XCTFail("Unexpected verifier error type", file: file, line: line)
        }
    }
}

private actor TestJWKSLoader: CloudflareAccessJWKSLoading {
    private let responses: [Data]
    private let delayNanoseconds: UInt64
    private var requestURLs: [URL] = []

    init(responses: [Data], delayNanoseconds: UInt64 = 0) {
        self.responses = responses
        self.delayNanoseconds = delayNanoseconds
    }

    func load(from url: URL) async throws -> Data {
        requestURLs.append(url)
        if delayNanoseconds > 0 {
            try await Task.sleep(nanoseconds: delayNanoseconds)
        }
        let index = min(requestURLs.count - 1, responses.count - 1)
        return responses[index]
    }

    func requestCount() -> Int {
        requestURLs.count
    }

    func requestedURLs() -> [URL] {
        requestURLs
    }
}

private struct TestFixtureError: Error {
    let reason: String
}

private final class TestRSAKeyPair {
    let keyIdentifier: String
    private let privateKey: SecKey
    private let modulus: Data
    private let exponent: Data

    init(keyIdentifier: String) throws {
        self.keyIdentifier = keyIdentifier
        let attributes: [String: Any] = [
            kSecAttrKeyType as String: kSecAttrKeyTypeRSA,
            kSecAttrKeySizeInBits as String: 2048,
        ]
        var keyError: Unmanaged<CFError>?
        guard let privateKey = SecKeyCreateRandomKey(attributes as CFDictionary, &keyError),
              let publicKey = SecKeyCopyPublicKey(privateKey) else {
            throw TestFixtureError(reason: "RSA test key generation failed")
        }
        var publicKeyError: Unmanaged<CFError>?
        guard let representation = SecKeyCopyExternalRepresentation(publicKey, &publicKeyError) as Data? else {
            throw TestFixtureError(reason: "RSA public key export failed")
        }
        let components = try Self.readRSAPublicComponents(representation)
        self.privateKey = privateKey
        self.modulus = components.modulus
        self.exponent = components.exponent
    }

    func jwks(
        publicCertificateMetadata: Bool = false,
        duplicateKeyIdentifier: Bool = false
    ) throws -> Data {
        let key = publicJWK()
        var keys = [key]
        if duplicateKeyIdentifier {
            keys.append(key)
        }
        var document: [String: Any] = ["keys": keys]
        if publicCertificateMetadata {
            document["public_cert"] = [
                "kid": keyIdentifier,
                "cert": "-----BEGIN CERTIFICATE-----\nsynthetic-certificate\n-----END CERTIFICATE-----",
            ]
            document["public_certs"] = [[
                "kid": keyIdentifier,
                "cert": "-----BEGIN CERTIFICATE-----\nsynthetic-certificate\n-----END CERTIFICATE-----",
            ]]
        }
        return try JSONSerialization.data(withJSONObject: document, options: [.sortedKeys])
    }

    func token(
        claims: [String: Any],
        algorithm: String = "RS256",
        additionalHeader: [String: Any] = [:]
    ) throws -> String {
        var header: [String: Any] = [
            "alg": algorithm,
            "kid": keyIdentifier,
            "typ": "JWT",
        ]
        header.merge(additionalHeader) { _, replacement in replacement }
        let headerBytes = try JSONSerialization.data(withJSONObject: header, options: [.sortedKeys])
        let claimsBytes = try JSONSerialization.data(withJSONObject: claims, options: [.sortedKeys])
        let signingInput = "\(Self.encodeBase64URL(headerBytes)).\(Self.encodeBase64URL(claimsBytes))"
        let signingAlgorithm = SecKeyAlgorithm.rsaSignatureMessagePKCS1v15SHA256
        guard SecKeyIsAlgorithmSupported(privateKey, .sign, signingAlgorithm) else {
            throw TestFixtureError(reason: "RSA signing algorithm unavailable")
        }
        var signatureError: Unmanaged<CFError>?
        guard let signature = SecKeyCreateSignature(
            privateKey,
            signingAlgorithm,
            Data(signingInput.utf8) as CFData,
            &signatureError
        ) as Data? else {
            throw TestFixtureError(reason: "RSA test token signing failed")
        }
        return "\(signingInput).\(Self.encodeBase64URL(signature))"
    }

    private func publicJWK() -> [String: String] {
        [
            "kty": "RSA",
            "alg": "RS256",
            "use": "sig",
            "kid": keyIdentifier,
            "n": Self.encodeBase64URL(modulus),
            "e": Self.encodeBase64URL(exponent),
        ]
    }

    private static func encodeBase64URL(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    private static func readRSAPublicComponents(_ data: Data) throws -> (modulus: Data, exponent: Data) {
        let bytes = Array(data)
        var offset = 0

        func readLength(endingAt limit: Int) throws -> Int {
            guard offset < limit else {
                throw TestFixtureError(reason: "Malformed RSA public key")
            }
            let first = bytes[offset]
            offset += 1
            if first & 0x80 == 0 {
                return Int(first)
            }
            let byteCount = Int(first & 0x7F)
            guard (1...4).contains(byteCount), offset + byteCount <= limit else {
                throw TestFixtureError(reason: "Malformed RSA public key")
            }
            var length = 0
            for _ in 0..<byteCount {
                length = (length << 8) | Int(bytes[offset])
                offset += 1
            }
            return length
        }

        guard offset < bytes.count, bytes[offset] == 0x30 else {
            throw TestFixtureError(reason: "Malformed RSA public key")
        }
        offset += 1
        let sequenceLength = try readLength(endingAt: bytes.count)
        let sequenceEnd = offset + sequenceLength
        guard sequenceEnd <= bytes.count else {
            throw TestFixtureError(reason: "Malformed RSA public key")
        }

        func readInteger() throws -> Data {
            guard offset < sequenceEnd, bytes[offset] == 0x02 else {
                throw TestFixtureError(reason: "Malformed RSA public key")
            }
            offset += 1
            let length = try readLength(endingAt: sequenceEnd)
            guard length > 0, offset + length <= sequenceEnd else {
                throw TestFixtureError(reason: "Malformed RSA public key")
            }
            var integer = Array(bytes[offset..<(offset + length)])
            offset += length
            while integer.count > 1, integer.first == 0 {
                integer.removeFirst()
            }
            return Data(integer)
        }

        return (try readInteger(), try readInteger())
    }
}
