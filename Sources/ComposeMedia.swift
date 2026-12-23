import AppKit
import AVFoundation
import ImageIO
import UniformTypeIdentifiers

enum ComposeAttachmentKind: String, Codable, Hashable {
    case image
    case gif
    case video

    var isPlayable: Bool {
        self != .image
    }

    var label: String {
        switch self {
        case .image:
            return "Image"
        case .gif:
            return "GIF"
        case .video:
            return "Video"
        }
    }
}

struct UploadSource: Sendable {
    let data: Data
    let mimeType: String
}

struct LoadedVideoAttachment: Sendable {
    let data: Data
    let mimeType: String
    let filename: String
    let thumbnailData: Data?
    let duration: TimeInterval
}

enum ComposeMediaError: LocalizedError {
    case unsupportedVideo
    case videoTooLarge
    case videoTooLong
    case unreadableVideo
    case gifTooLarge

    var errorDescription: String? {
        switch self {
        case .unsupportedVideo:
            return "Choose an MP4 or MOV video."
        case .videoTooLarge:
            return "Videos must be 500 MB or smaller."
        case .videoTooLong:
            return "Videos must be 2 minutes 20 seconds or shorter."
        case .unreadableVideo:
            return "This video could not be read."
        case .gifTooLarge:
            return "GIFs must be 15 MB or smaller."
        }
    }
}

enum ComposeMedia {
    /// `app.bsky.embed.images` rejects blobs over 2,000,000 bytes when the
    /// skeet is created, even though the PDS may accept larger uploads.
    static let maxImageBytes = 1_950_000
    static let maxGIFBytes = 15_000_000
    static let maxVideoBytes = 500 * 1024 * 1024
    static let maxVideoDuration: TimeInterval = 140

    static let supportedImageMIMETypes: Set<String> = [
        "image/jpeg",
        "image/png",
        "image/gif",
        "image/webp"
    ]

    static let supportedVideoMIMETypes: Set<String> = [
        "video/mp4",
        "video/quicktime"
    ]

    static let supportedVideoExtensions: Set<String> = [
        "mp4",
        "mov",
        "m4v"
    ]

    static func kind(
        forMimeType mimeType: String,
        filename: String
    ) -> ComposeAttachmentKind {
        let mime = normalizedMimeType(mimeType, filename: filename)
        let ext = fileExtension(filename: filename)

        if mime == "image/gif" || ext == "gif" {
            return .gif
        }
        if mime.hasPrefix("video/")
            || supportedVideoExtensions.contains(ext)
            || UTType(filenameExtension: ext)?.conforms(to: .movie) == true {
            return .video
        }
        return .image
    }

    static func normalizedMimeType(_ mimeType: String, filename: String) -> String {
        let ext = fileExtension(filename: filename)
        switch ext {
        case "gif":
            return "image/gif"
        case "mp4", "m4v":
            return "video/mp4"
        case "mov":
            return "video/quicktime"
        default:
            return mimeType.lowercased()
        }
    }

    static func fileExtension(
        forMimeType mimeType: String,
        filename: String
    ) -> String {
        let existing = fileExtension(filename: filename)
        if !existing.isEmpty {
            return existing
        }

        switch mimeType.lowercased() {
        case "image/gif":
            return "gif"
        case "video/quicktime":
            return "mov"
        case "video/mp4", "video/x-m4v":
            return "mp4"
        case "image/png":
            return "png"
        case "image/webp":
            return "webp"
        case "image/jpeg":
            return "jpg"
        default:
            return "bin"
        }
    }

    /// Bluesky accepts JPEG, PNG, GIF, and WebP. iPhone photos are often HEIC
    /// and large originals can exceed the limit, so normalize before upload.
    static func prepare(_ source: UploadSource) -> UploadSource {
        let kind = kind(forMimeType: source.mimeType, filename: "")
        guard kind == .image else {
            return source
        }

        let mimeType = source.mimeType.lowercased()
        let properties = imageProperties(source.data)
        let dimensions = properties?.dimensions ?? (0, 0)
        let fitsLimit = source.data.count <= maxImageBytes
            && max(dimensions.0, dimensions.1) <= 4096

        if supportedImageMIMETypes.contains(mimeType), fitsLimit {
            return source
        }

        guard let imageSource = CGImageSourceCreateWithData(
            source.data as CFData,
            nil
        ) else {
            return source
        }

        if properties?.hasAlpha == true,
           let png = encode(imageSource, maxPixel: 2048, type: .png),
           png.count <= maxImageBytes {
            return UploadSource(data: png, mimeType: "image/png")
        }

        let attempts: [(pixel: Int, quality: CGFloat)] = [
            (2048, 0.85),
            (1600, 0.75),
            (1200, 0.65),
            (1024, 0.55),
            (800, 0.5)
        ]
        for attempt in attempts {
            if let jpeg = encode(
                imageSource,
                maxPixel: attempt.pixel,
                type: .jpeg,
                quality: attempt.quality
            ), jpeg.count <= maxImageBytes {
                return UploadSource(data: jpeg, mimeType: "image/jpeg")
            }
        }

        if let jpeg = encode(imageSource, maxPixel: 640, type: .jpeg, quality: 0.45) {
            return UploadSource(data: jpeg, mimeType: "image/jpeg")
        }

        return source
    }

    static func mimeType(for data: Data) -> String? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let rawType = CGImageSourceGetType(source) else {
            return nil
        }
        return UTType(rawType as String)?.preferredMIMEType
    }

    static func mimeType(forFileAt url: URL) -> String? {
        let ext = fileExtension(filename: url.lastPathComponent)
        if let type = UTType(filenameExtension: ext),
           let mime = type.preferredMIMEType {
            return normalizedMimeType(mime, filename: url.lastPathComponent)
        }
        guard let data = try? Data(contentsOf: url, options: .mappedIfSafe) else {
            return nil
        }
        return mimeType(for: data)
    }

    static func loadVideo(from url: URL) async throws -> LoadedVideoAttachment {
        guard url.isFileURL else {
            throw ComposeMediaError.unreadableVideo
        }

        let ext = fileExtension(filename: url.lastPathComponent)
        guard supportedVideoExtensions.contains(ext) else {
            throw ComposeMediaError.unsupportedVideo
        }

        let mimeType = normalizedMimeType(
            UTType(filenameExtension: ext)?.preferredMIMEType ?? "video/mp4",
            filename: url.lastPathComponent
        )
        guard supportedVideoMIMETypes.contains(mimeType) else {
            throw ComposeMediaError.unsupportedVideo
        }

        let fileSize = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        guard fileSize <= maxVideoBytes else {
            throw ComposeMediaError.videoTooLarge
        }

        let data: Data
        do {
            data = try Data(contentsOf: url, options: .mappedIfSafe)
        } catch {
            throw ComposeMediaError.unreadableVideo
        }
        guard data.count <= maxVideoBytes else {
            throw ComposeMediaError.videoTooLarge
        }

        let asset = AVURLAsset(url: url)
        let duration = try? await asset.load(.duration)
        let seconds = duration.map(CMTimeGetSeconds) ?? 0
        guard seconds.isFinite, seconds > 0 else {
            throw ComposeMediaError.unreadableVideo
        }
        guard seconds <= maxVideoDuration else {
            throw ComposeMediaError.videoTooLong
        }

        return LoadedVideoAttachment(
            data: data,
            mimeType: mimeType,
            filename: url.lastPathComponent,
            thumbnailData: await videoThumbnailData(for: asset),
            duration: seconds
        )
    }

    static func videoThumbnailData(
        for data: Data,
        filename: String
    ) async -> Data? {
        guard let url = writeTemporaryMedia(
            data: data,
            filename: filename,
            mimeType: "video/mp4"
        ) else {
            return nil
        }
        defer { try? FileManager.default.removeItem(at: url) }

        let asset = AVURLAsset(url: url)
        return await videoThumbnailData(for: asset)
    }

    static func uploadPayload(
        source: UploadSource,
        kind: ComposeAttachmentKind,
        filename: String,
        altText: String,
        isSensitive: Bool
    ) -> [String: Any] {
        var uploadMimeType = normalizedMimeType(
            source.mimeType,
            filename: filename
        )
        if kind == .gif {
            uploadMimeType = "image/gif"
        } else if kind == .video, !uploadMimeType.hasPrefix("video/") {
            uploadMimeType = "video/mp4"
        }
        var payload: [String: Any] = [
            "mime_type": uploadMimeType,
            "media_kind": kind.rawValue
        ]

        if kind == .gif {
            // Bluesky posts GIFs as video. Convert here, keeping each frame's
            // delay, rather than letting the timing be lost.
            let url = FileManager.default.temporaryDirectory
                .appendingPathComponent("SunsetMedia", isDirectory: true)
                .appendingPathComponent(UUID().uuidString)
                .appendingPathExtension("mp4")
            do {
                try FileManager.default.createDirectory(
                    at: url.deletingLastPathComponent(),
                    withIntermediateDirectories: true
                )
                try GIFVideoEncoder.encode(source.data, to: url)
                try? FileManager.default.setAttributes(
                    [.posixPermissions: 0o600],
                    ofItemAtPath: url.path
                )
            } catch {
                try? FileManager.default.removeItem(at: url)
                payload["error"] = "This GIF could not be converted for posting."
                return payload
            }
            payload["mime_type"] = "video/mp4"
            payload["path"] = url.path
            payload["filename"] = (filename as NSString).deletingPathExtension + ".mp4"
            payload["temporary"] = true
        } else if kind.isPlayable {
            guard let url = writeTemporaryMedia(
                data: source.data,
                filename: filename,
                mimeType: uploadMimeType
            ) else {
                payload["error"] = "The attached media could not be prepared."
                return payload
            }
            payload["path"] = url.path
            payload["temporary"] = true
        } else {
            payload["data"] = source.data.base64EncodedString()
        }

        let trimmedAlt = altText.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedAlt.isEmpty {
            payload["alt_text"] = String(trimmedAlt.prefix(1_000))
        }
        if isSensitive {
            payload["sensitive"] = true
        }
        return payload
    }

    static func fileURL(from item: Any?) -> URL? {
        if let url = item as? URL {
            return url
        }
        if let string = item as? String {
            if string.hasPrefix("file://"), let url = URL(string: string) {
                return url
            }
            if string.hasPrefix("/") {
                return URL(fileURLWithPath: string)
            }
        }
        if let data = item as? Data {
            if let url = URL(dataRepresentation: data, relativeTo: nil) {
                return url
            }
            if let string = String(data: data, encoding: .utf8) {
                if string.hasPrefix("file://"), let url = URL(string: string) {
                    return url
                }
                if string.hasPrefix("/") {
                    return URL(fileURLWithPath: string)
                }
            }
        }
        return nil
    }

    private static func fileExtension(filename: String) -> String {
        let ext = (filename as NSString).pathExtension.lowercased()
        return ext
    }

    private static func imageProperties(_ data: Data) -> (dimensions: (Int, Int), hasAlpha: Bool)? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let raw = CGImageSourceCopyPropertiesAtIndex(source, 0, nil)
                as? [CFString: Any] else {
            return nil
        }
        let width = (raw[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue ?? 0
        let height = (raw[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue ?? 0
        let hasAlpha = (raw[kCGImagePropertyHasAlpha] as? NSNumber)?.boolValue ?? false
        return ((width, height), hasAlpha)
    }

    private static func encode(
        _ source: CGImageSource,
        maxPixel: Int,
        type: UTType,
        quality: CGFloat = 0.85
    ) -> Data? {
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixel,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(
            source,
            0,
            options as CFDictionary
        ) else {
            return nil
        }
        return encode(image, type: type, quality: quality)
    }

    private static func encode(
        _ image: CGImage,
        type: UTType,
        quality: CGFloat = 0.85
    ) -> Data? {
        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            output,
            type.identifier as CFString,
            1,
            nil
        ) else {
            return nil
        }

        var properties: [CFString: Any] = [:]
        if type == .jpeg {
            properties[kCGImageDestinationLossyCompressionQuality] = quality
        }
        CGImageDestinationAddImage(destination, image, properties as CFDictionary)
        guard CGImageDestinationFinalize(destination) else {
            return nil
        }
        return output as Data
    }

    private static func videoThumbnailData(for asset: AVAsset) async -> Data? {
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 1_000, height: 1_000)

        return await withCheckedContinuation { continuation in
            generator.generateCGImagesAsynchronously(
                forTimes: [NSValue(time: .zero)]
            ) { _, image, _, result, _ in
                guard result == .succeeded, let image else {
                    continuation.resume(returning: nil)
                    return
                }
                continuation.resume(
                    returning: encode(image, type: .jpeg, quality: 0.8)
                )
            }
        }
    }

    private static func writeTemporaryMedia(
        data: Data,
        filename: String,
        mimeType: String
    ) -> URL? {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("SunsetMedia", isDirectory: true)
        do {
            try FileManager.default.createDirectory(
                at: directory,
                withIntermediateDirectories: true
            )
            let ext = fileExtension(forMimeType: mimeType, filename: filename)
            let url = directory
                .appendingPathComponent(UUID().uuidString)
                .appendingPathExtension(ext)
            try data.write(to: url, options: .atomic)
            try? FileManager.default.setAttributes(
                [.posixPermissions: 0o600],
                ofItemAtPath: url.path
            )
            return url
        } catch {
            return nil
        }
    }
}
