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
