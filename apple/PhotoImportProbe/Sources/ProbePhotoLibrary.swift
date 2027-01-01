import AVFoundation
import Foundation
import ImageIO
import Photos
import UniformTypeIdentifiers

struct VaultOriginalMedia {
    let filenameExtension: String
    let resourceType: PHAssetResourceType
    let contentType: UTType
}

enum VaultOriginalMediaError: Error {
    case unreadable
    case unsupported
}

enum ProbePhotoLibrary {
    static var hasReadWriteAuthorization: Bool {
        let status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        return status == .authorized || status == .limited
    }

    static func addOnlyAuthorizationStatus() -> PHAuthorizationStatus {
        PHPhotoLibrary.authorizationStatus(for: .addOnly)
    }

    static func requestAddOnlyAuthorization() async -> PHAuthorizationStatus {
        await withCheckedContinuation { continuation in
            PHPhotoLibrary.requestAuthorization(for: .addOnly) { status in
                continuation.resume(returning: status)
            }
        }
    }

    static func importVerifiedPNG(_ photoData: Data, originalFilename: String) async -> Bool {
        await withCheckedContinuation { continuation in
            PHPhotoLibrary.shared().performChanges({
                let request = PHAssetCreationRequest.forAsset()
                let options = PHAssetResourceCreationOptions()
                options.originalFilename = originalFilename
                request.addResource(with: .photo, data: photoData, options: options)
            }) { succeeded, _ in
                continuation.resume(returning: succeeded)
            }
        }
    }

    /// Identifies supported image bytes with ImageIO and video bytes with AVFoundation.
    /// The URL may have no extension; content inspection remains authoritative.
    static func identifyVaultOriginal(at url: URL) async throws -> VaultOriginalMedia {
        guard url.isFileURL else { throw VaultOriginalMediaError.unreadable }
        guard FileManager.default.isReadableFile(atPath: url.path) else {
            throw VaultOriginalMediaError.unreadable
        }

        if let source = CGImageSourceCreateWithURL(url as CFURL, nil),
           let sourceType = CGImageSourceGetType(source) as String?,
           let type = UTType(sourceType),
           type.conforms(to: .image),
           let filenameExtension = type.preferredFilenameExtension {
            return VaultOriginalMedia(
                filenameExtension: filenameExtension,
                resourceType: .photo,
                contentType: type
            )
        }

        let asset = AVURLAsset(url: url)
        do {
            let tracks = try await asset.load(.tracks)
            guard tracks.contains(where: { $0.mediaType == .video }) else {
                throw VaultOriginalMediaError.unsupported
            }
        } catch let error as VaultOriginalMediaError {
            throw error
        } catch {
            throw VaultOriginalMediaError.unsupported
        }

        // AVFoundation has parsed a video track. Determine the MOV or MP4
        // resource type from a supported suffix or the file type box.
        let suffix = url.pathExtension.lowercased()
        let videoType: UTType
        if suffix == "mp4", let mp4 = UTType(filenameExtension: suffix), mp4.conforms(to: .movie) {
            videoType = mp4
        } else if suffix == "mov", let mov = UTType(filenameExtension: suffix), mov.conforms(to: .movie) {
            videoType = mov
        } else if suffix.isEmpty, let detectedType = try identifyExtensionlessVideoContainer(at: url) {
            videoType = detectedType
        } else {
            throw VaultOriginalMediaError.unsupported
        }

        guard let filenameExtension = videoType.preferredFilenameExtension else {
            throw VaultOriginalMediaError.unsupported
        }
        return VaultOriginalMedia(
            filenameExtension: filenameExtension,
            resourceType: .video,
            contentType: videoType
        )
    }

    private static func identifyExtensionlessVideoContainer(at url: URL) throws -> UTType? {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        guard let header = try handle.read(upToCount: 12),
              header.count >= 12,
              header[4..<8].elementsEqual(Data("ftyp".utf8)) else {
            return nil
        }
        let brand = String(decoding: header[8..<12], as: UTF8.self)
        if brand == "qt  " { return .quickTimeMovie }
        let mp4Brands: Set<String> = ["isom", "iso2", "iso3", "iso4", "iso5", "iso6", "mp41", "mp42", "avc1", "M4V "]
        return mp4Brands.contains(brand) ? UTType(filenameExtension: "mp4") : nil
    }

    /// Adds the already verified staged file as a Photos resource without copying
    /// its bytes through application memory or changing the source URL.
    static func importVerifiedVaultOriginal(
        at url: URL,
        media: VaultOriginalMedia,
        originalFilename: String
    ) async -> Bool {
        await withCheckedContinuation { continuation in
            PHPhotoLibrary.shared().performChanges({
                let request = PHAssetCreationRequest.forAsset()
                let options = PHAssetResourceCreationOptions()
                options.originalFilename = originalFilename
                if #available(macOS 26.0, *) {
                    options.contentType = media.contentType
                } else {
                    options.uniformTypeIdentifier = media.contentType.identifier
                }
                request.addResource(with: media.resourceType, fileURL: url, options: options)
            }) { succeeded, _ in
                continuation.resume(returning: succeeded)
            }
        }
    }
}
