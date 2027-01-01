import AppKit
import Darwin
import Dispatch
import SwiftUI

@main
enum PhotoImportProbeMain {
    static func main() {
        let arguments = Array(CommandLine.arguments.dropFirst())
        guard !arguments.isEmpty else {
            PhotoImportProbeApp.main()
            return
        }

        let isAuthorizationRequest = arguments == ["--authorize-photos"]
        if isAuthorizationRequest {
            NSApplication.shared.setActivationPolicy(.regular)
        }
        Task { @MainActor in
            let exitCode = await PhotoImportProbeCLI.run(arguments: arguments)
            exit(exitCode)
        }

        if isAuthorizationRequest {
            NSApplication.shared.run()
        } else {
            dispatchMain()
        }
    }
}

struct PhotoImportProbeApp: App {
    var body: some Scene {
        WindowGroup {
            PhotoImportProbeView()
        }
    }
}
