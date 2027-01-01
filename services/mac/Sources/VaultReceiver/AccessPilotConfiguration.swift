import CryptoKit
import Foundation

struct AccessPilotConfiguration: Sendable {
    let issuer: URL
    let audience: String
    let subject: UUID
    let apiHost: String
    let webOrigin: String
    let port: Int
    let ownerID: String
    let storageRoot: URL

    init(environment: [String: String]) throws {
        guard let root = environment["VAULT_ROOT"], root.hasPrefix("/"),
              let rawPort = environment["VAULT_PORT"], let port = Int(rawPort),
              (1...65_535).contains(port), String(port) == rawPort,
              let team = environment["VAULT_ACCESS_TEAM_DOMAIN"], Self.isHostname(team),
              team.hasSuffix(".cloudflareaccess.com"), team.split(separator: ".").count == 3,
              let issuer = URL(string: "https://\(team)"),
              let audience = environment["VAULT_ACCESS_AUDIENCE"], Self.isDigest(audience),
              let rawSubject = environment["VAULT_ACCESS_SUBJECT"],
              let subject = UUID(uuidString: rawSubject),
              let apiHost = environment["VAULT_ACCESS_API_HOST"], Self.isHostname(apiHost),
              let webOrigin = environment["VAULT_ACCESS_WEB_ORIGIN"],
              let webHost = URLComponents(string: webOrigin)?.host, Self.isHostname(webHost),
              webOrigin == "https://\(webHost)", webHost != apiHost,
              environment["VAULT_MOCK_TOKEN"] == nil else {
            throw ConfigurationError.invalidAccessPilot
        }
        let base = URL(fileURLWithPath: root, isDirectory: true).standardizedFileURL
        guard base.path != "/" else { throw ConfigurationError.invalidAccessPilot }

        self.issuer = issuer
        self.audience = audience
        self.subject = subject
        self.apiHost = apiHost
        self.webOrigin = webOrigin
        self.port = port

        let principal = "\(issuer.absoluteString)\n\(audience)\n\(subject.uuidString.lowercased())"
        ownerID = "access-\(Self.digest(Data(principal.utf8)))"
        storageRoot = base.appendingPathComponent(ownerID, isDirectory: true)
    }

    static func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private static func isDigest(_ text: String) -> Bool {
        text.utf8.count == 64 && text.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    private static func isHostname(_ host: String) -> Bool {
        let labels = host.split(separator: ".", omittingEmptySubsequences: false)
        return host.utf8.count <= 253 && labels.count >= 2 && labels.allSatisfy { label in
            (1...63).contains(label.utf8.count) && label.first != "-" && label.last != "-"
                && label.utf8.allSatisfy { (48...57).contains($0) || (97...122).contains($0) || $0 == 45 }
        }
    }

    enum ConfigurationError: Error {
        case invalidAccessPilot
    }
}
