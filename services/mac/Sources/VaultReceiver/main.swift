import Darwin
import Foundation
import Vapor
import VaultStorage

@main
enum VaultReceiverCommand {
    static func main() async {
        do {
            try await run()
        } catch let error as StorageError {
            fail("storage_error:\(error.code)")
        } catch is AccessPilotConfiguration.ConfigurationError {
            fail("invalid_access_configuration")
        } catch {
            fail("receiver_failed")
        }
    }

    private static func run() async throws {
        let arguments = Array(CommandLine.arguments.dropFirst())
        guard let command = arguments.first else {
            throw CLIError.invalidArguments
        }
        switch command {
        case "serve", "serve-access":
            guard arguments.count == 1 else {
                throw CLIError.invalidArguments
            }
            if command == "serve-access" {
                try await serveAccessPilot()
            } else {
                try await serve()
            }
        case "serve-lan":
            let options = try parseOptions(Array(arguments.dropFirst()))
            guard Set(options.keys) == Set(["token-file", "owner-id", "socket", "data-root"]),
                  let tokenPath = options["token-file"], let ownerID = options["owner-id"],
                  let socketPath = options["socket"],
                  let rootPath = options["data-root"], !rootPath.isEmpty,
                  isLANOwnerID(ownerID), LANUnixSocketPath.isSafeAndUnused(socketPath) else {
                throw CLIError.invalidArguments
            }
            let token = try readPrivateCapability(at: tokenPath)
            let store = try VaultStore(root: URL(fileURLWithPath: rootPath, isDirectory: true), ownerID: ownerID)
            let fingerprint = try ReceiverApplication.signingKeyFingerprint(for: await store.session(), ownerID: ownerID)
            let app = try await ReceiverApplication.makeLAN(store: store, token: token)
            try await runLANServer(app, socketPath: socketPath, fingerprint: fingerprint)
        case "export-lan":
            let raw = Array(arguments.dropFirst())
            guard raw.count == 6 || raw.count == 7 else { throw CLIError.invalidArguments }
            let options = try parseOptions(Array(raw.prefix(4)))
            guard Set(options.keys) == Set(["owner-id", "data-root"]),
                  let ownerID = options["owner-id"], isLANOwnerID(ownerID),
                  let rootPath = options["data-root"], !rootPath.isEmpty,
                  let uploadID = UUID(uuidString: raw[4]), !raw[5].isEmpty,
                  raw.count == 6 || raw[6] == "--json" else { throw CLIError.invalidArguments }
            let store = try VaultStore(root: URL(fileURLWithPath: rootPath, isDirectory: true), ownerID: ownerID)
            let original = try await store.export(uploadID: uploadID, to: URL(fileURLWithPath: raw[5]))
            if raw.count == 7 {
                var output = try JSONEncoder().encode(original)
                output.append(0x0A)
                try FileHandle.standardOutput.write(contentsOf: output)
            } else {
                print("EXPORTED")
            }
        case "export", "export-access":
            let jsonOutput = arguments.count == 4 && arguments[3] == "--json"
            guard arguments.count == 3 || jsonOutput else {
                throw CLIError.invalidArguments
            }
            let rawUploadID = arguments[1]
            let targetPath = arguments[2]
            guard let uploadID = UUID(uuidString: rawUploadID),
                  let rootPath = ProcessInfo.processInfo.environment["VAULT_ROOT"],
                  !rootPath.isEmpty,
                  !targetPath.isEmpty else {
                throw CLIError.invalidArguments
            }
            let store: VaultStore
            if command == "export-access" {
                let configuration = try AccessPilotConfiguration(environment: ProcessInfo.processInfo.environment)
                store = try VaultStore(root: configuration.storageRoot, ownerID: configuration.ownerID)
            } else {
                store = try VaultStore(root: URL(fileURLWithPath: rootPath, isDirectory: true))
            }
            let original = try await store.export(uploadID: uploadID, to: URL(fileURLWithPath: targetPath))
            if jsonOutput {
                var output = try JSONEncoder().encode(original)
                output.append(0x0A)
                try FileHandle.standardOutput.write(contentsOf: output)
            } else {
                print("EXPORTED")
            }
        default:
            throw CLIError.invalidArguments
        }
    }

    private static func serve() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard let rootPath = environment["VAULT_ROOT"], !rootPath.isEmpty,
              let webRootPath = environment["VAULT_WEB_ROOT"], !webRootPath.isEmpty,
              let token = environment["VAULT_MOCK_TOKEN"] else {
            throw CLIError.invalidConfiguration
        }

        let port: Int
        if let rawPort = environment["VAULT_PORT"] {
            guard let parsed = Int(rawPort), (0...65_535).contains(parsed) else {
                throw CLIError.invalidConfiguration
            }
            port = parsed
        } else {
            port = 0
        }

        let store = try VaultStore(root: URL(fileURLWithPath: rootPath, isDirectory: true))
        let fingerprint = try ReceiverApplication.signingKeyFingerprint(for: await store.session())
        let app = try await ReceiverApplication.make(
            store: store,
            token: token,
            webRoot: URL(fileURLWithPath: webRootPath, isDirectory: true),
            port: port
        )
        try await runServer(app, port: port, fingerprint: fingerprint)
    }

    private static func serveAccessPilot() async throws {
        let configuration = try AccessPilotConfiguration(environment: ProcessInfo.processInfo.environment)
        let verifier = CloudflareAccessVerifier(
            issuer: configuration.issuer, audience: configuration.audience, subject: configuration.subject
        )
        let pilot = try await ReceiverApplication.makeAccessPilot(configuration: configuration) { assertion in
            try await verifier.authenticate(assertion)
        }
        try await runServer(pilot.app, port: configuration.port, fingerprint: pilot.fingerprint)
    }

    private static func parseOptions(_ arguments: [String]) throws -> [String: String] {
        guard arguments.count.isMultiple(of: 2) else { throw CLIError.invalidArguments }
        var result: [String: String] = [:]
        for pair in stride(from: 0, to: arguments.count, by: 2) {
            let key = arguments[pair]
            guard key.hasPrefix("--"), key.count > 2,
                  result[String(key.dropFirst(2))] == nil else { throw CLIError.invalidArguments }
            result[String(key.dropFirst(2))] = arguments[pair + 1]
        }
        return result
    }

    private static func isLANOwnerID(_ value: String) -> Bool {
        guard value.hasPrefix("lan-"), let uuid = UUID(uuidString: String(value.dropFirst(4))) else { return false }
        return value == "lan-\(uuid.uuidString.lowercased())"
    }

    private static func readPrivateCapability(at path: String) throws -> String {
        let descriptor = open(path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else { throw CLIError.invalidConfiguration }
        defer { _ = close(descriptor) }
        var info = stat()
        guard fstat(descriptor, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG,
              info.st_uid == getuid(), (info.st_mode & 0o077) == 0,
              info.st_size == 64 else { throw CLIError.invalidConfiguration }
        var bytes = [UInt8](repeating: 0, count: 65)
        let count = read(descriptor, &bytes, bytes.count)
        guard count == 64, bytes.prefix(64).allSatisfy({
            (48...57).contains($0) || (97...102).contains($0)
        }) else { throw CLIError.invalidConfiguration }
        return String(decoding: bytes.prefix(64), as: UTF8.self)
    }

    private static func runLANServer(_ app: Application, socketPath: String, fingerprint: String) async throws {
        let previousMask = umask(0o177)
        do {
            try await app.server.start(address: .unixDomainSocket(path: socketPath))
        } catch {
            _ = umask(previousMask)
            try? await app.asyncShutdown()
            throw error
        }
        _ = umask(previousMask)
        guard LANUnixSocketPath.isPrivateSocket(socketPath) else {
            try? await app.asyncShutdown()
            throw CLIError.invalidConfiguration
        }
        let startup = "PUBLIC_KEY_SHA256=\(fingerprint)\nLISTENING=unix:\(socketPath)\n"
        FileHandle.standardOutput.write(Data(startup.utf8))
        do {
            try await app.server.onShutdown.get()
        } catch {
            try? await app.asyncShutdown()
            throw error
        }
        try await app.asyncShutdown()
    }

    private static func runServer(_ app: Application, port: Int, fingerprint: String) async throws {
        do {
            try await app.server.start(address: .hostname("127.0.0.1", port: port))
            let actualPort = app.http.server.shared.localAddress?.port ?? port
            let startup = "PUBLIC_KEY_SHA256=\(fingerprint)\nLISTENING=http://127.0.0.1:\(actualPort)\n"
            FileHandle.standardOutput.write(Data(startup.utf8))
            try await app.server.onShutdown.get()
        } catch {
            try? await app.asyncShutdown()
            throw error
        }
        try await app.asyncShutdown()
    }

    private static func fail(_ message: String) -> Never {
        FileHandle.standardError.write(Data("VaultReceiver \(message)\n".utf8))
        Darwin.exit(EXIT_FAILURE)
    }
}

private enum CLIError: Error {
    case invalidArguments
    case invalidConfiguration
}
