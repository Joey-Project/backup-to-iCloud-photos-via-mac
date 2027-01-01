import Photos
import SwiftUI
import UniformTypeIdentifiers

struct PhotoImportProbeView: View {
    @State private var operatorConfirmed = false
    @State private var isFileImporterPresented = false
    @State private var isImporting = false
    @State private var isTerminal = false
    @State private var verifiedPhotoData: Data?
    @State private var statusMessage = "Confirm the isolated test account before choosing a file."

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                Text("Photo Import Probe")
                    .font(.largeTitle.weight(.semibold))
                    .fixedSize(horizontal: false, vertical: true)

                Text("Import one pinned synthetic PNG into an explicitly designated test library.")
                    .font(.body)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                Toggle(
                    "I confirm this is a separate local macOS account with an empty designated System Photo Library and iCloud Photos turned off.",
                    isOn: $operatorConfirmed
                )
                .disabled(isImporting || isTerminal)

                Text("The app does not inspect the library or iCloud state. It checks Photos permission only after you choose Import.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                Button("Choose pinned synthetic PNG…") {
                    isFileImporterPresented = true
                }
                .disabled(!operatorConfirmed || isImporting || isTerminal)

                if verifiedPhotoData != nil {
                    Label("Pinned synthetic PNG verified", systemImage: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                        .accessibilityElement(children: .combine)
                }

                Button("Import synthetic PNG into Photos") {
                    Task {
                        await importVerifiedPhoto()
                    }
                }
                .disabled(!operatorConfirmed || verifiedPhotoData == nil || isImporting || isTerminal)
                .buttonStyle(.borderedProminent)

                Text(statusMessage)
                    .font(.callout)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: 640, alignment: .leading)
            .padding(28)
            .frame(maxWidth: .infinity, alignment: .topLeading)
        }
        .frame(minWidth: 400, minHeight: 440)
        .fileImporter(
            isPresented: $isFileImporterPresented,
            allowedContentTypes: [.png],
            allowsMultipleSelection: false,
            onCompletion: handleFileSelection
        )
    }

    private func handleFileSelection(_ result: Result<[URL], Error>) {
        switch result {
        case .success(let urls):
            guard let url = urls.first, urls.count == 1, url.pathExtension.lowercased() == "png" else {
                verifiedPhotoData = nil
                statusMessage = "Fixture: Choose one PNG file."
                return
            }

            guard url.startAccessingSecurityScopedResource() else {
                verifiedPhotoData = nil
                statusMessage = "Fixture: The selected file is unavailable for read-only access."
                return
            }
            defer { url.stopAccessingSecurityScopedResource() }

            do {
                verifiedPhotoData = try VerifiedProbePNG.load(from: url)
                statusMessage = "Fixture: The selected file matches the pinned synthetic PNG."
            } catch {
                verifiedPhotoData = nil
                statusMessage = "Fixture: The selected file does not match the pinned synthetic PNG."
            }

        case .failure:
            verifiedPhotoData = nil
            statusMessage = "Fixture: File selection was cancelled or unavailable."
        }
    }

    @MainActor
    private func importVerifiedPhoto() async {
        guard operatorConfirmed else {
            statusMessage = "Confirm the isolated test account before importing."
            return
        }
        guard !isImporting, !isTerminal else {
            return
        }
        guard let photoData = verifiedPhotoData else {
            statusMessage = "Fixture: Choose and verify the pinned synthetic PNG first."
            return
        }

        isImporting = true
        defer { isImporting = false }

        guard !hasReadWriteAuthorization else {
            isTerminal = true
            statusMessage = "This app already has Photos read/write access. The probe is blocked."
            return
        }

        var addOnlyStatus = PHPhotoLibrary.authorizationStatus(for: .addOnly)
        if addOnlyStatus == .notDetermined {
            addOnlyStatus = await requestAddOnlyAuthorization()
        }
        guard addOnlyStatus == .authorized else {
            statusMessage = "Photos add-only access is unavailable or was not granted."
            return
        }

        guard !hasReadWriteAuthorization else {
            isTerminal = true
            statusMessage = "Photos read/write access is now granted. The probe is blocked."
            return
        }

        let journal: ProbeJournal
        do {
            journal = try ProbeJournal(directory: journalDirectory())
        } catch {
            isTerminal = true
            statusMessage = "The durable import record could not be opened. Do not retry."
            return
        }

        let reservation: ProbeReservation
        do {
            switch try journal.reserve() {
            case .reserved(let newReservation):
                reservation = newReservation
            case .pending:
                isTerminal = true
                statusMessage = "An earlier import attempt is unresolved. Do not retry."
                return
            case .imported:
                isTerminal = true
                statusMessage = "This synthetic photo is already recorded as imported."
                return
            }
        } catch {
            isTerminal = true
            statusMessage = "A durable reservation could not be confirmed. Do not retry."
            return
        }

        let succeeded = await submitToPhotoLibrary(photoData)
        guard succeeded else {
            isTerminal = true
            statusMessage = "Import completion is unresolved. Reconcile the journal and Photos before any repeat."
            return
        }

        do {
            try journal.markImported(reservation: reservation)
            isTerminal = true
            statusMessage = "Imported: PhotoKit completed and the local journal recorded IMPORTED."
        } catch {
            isTerminal = true
            statusMessage = "PhotoKit completed, but IMPORTED could not be recorded. Reconcile before any repeat."
        }
    }

    private var hasReadWriteAuthorization: Bool {
        let status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        return status == .authorized || status == .limited
    }

    private func journalDirectory() throws -> URL {
        try FileManager.default.url(
            for: .applicationSupportDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: true
        )
        .appendingPathComponent("PhotoImportProbeImportJournal", isDirectory: true)
    }

    private func requestAddOnlyAuthorization() async -> PHAuthorizationStatus {
        await withCheckedContinuation { continuation in
            PHPhotoLibrary.requestAuthorization(for: .addOnly) { status in
                continuation.resume(returning: status)
            }
        }
    }

    private func submitToPhotoLibrary(_ photoData: Data) async -> Bool {
        await withCheckedContinuation { continuation in
            PHPhotoLibrary.shared().performChanges({
                let request = PHAssetCreationRequest.forAsset()
                let options = PHAssetResourceCreationOptions()
                options.originalFilename = "Photo-Vault-Import-Probe.png"
                request.addResource(with: .photo, data: photoData, options: options)
            }) { succeeded, _ in
                continuation.resume(returning: succeeded)
            }
        }
    }
}
