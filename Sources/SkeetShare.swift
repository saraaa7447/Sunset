import AppKit
import SwiftUI

enum SkeetLinkSettings {
    static let defaultDomain = "bsky.app"
    static let userDefaultsKey = "Sunset.SkeetLinkDomain"

    /// Keeps just the host part of the setting. Bluesky skeet links use the
    /// fixed `/profile/{handle}/post/{rkey}` path.
    static func normalizedDomain(_ raw: String) -> String {
        var value = raw.trimmingCharacters(in: .whitespacesAndNewlines)

        if let scheme = value.range(of: "://") {
            value = String(value[scheme.upperBound...])
        }
        if let slash = value.firstIndex(of: "/") {
            value = String(value[..<slash])
        }
        if let query = value.firstIndex(of: "?") {
            value = String(value[..<query])
        }
        if let fragment = value.firstIndex(of: "#") {
            value = String(value[..<fragment])
        }

        value = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty ? defaultDomain : value
    }

    /// Default link host for the signed-in account's PDS. ATProto records are
    /// portable, so providers without a known app view keep the Bluesky host.
    static func defaultDomain(for service: String?) -> String {
        guard let service, !service.isEmpty else { return defaultDomain }
        let host = normalizedDomain(service).lowercased()
        if host == "bsky.social" || host.hasSuffix(".bsky.social") || host == "bsky.app" {
            return defaultDomain
        }
        if host.contains("northsky") {
            return host == "northsky.app" ? host : "northsky.app"
        }
        return defaultDomain
    }

    static func link(for skeet: Skeet, domain: String) -> String {
        let host = normalizedDomain(domain)
        let handle = skeet.author.handle.trimmingCharacters(in: CharacterSet(charactersIn: "@"))
        return "https://\(host)/profile/\(handle)/post/\(skeetID(from: skeet.statusID))"
    }

    /// Extracts the record key from an AT URI, `uri|cid` pair, or bare rkey.
    static func skeetID(from statusID: String) -> String {
        let uri = statusID.split(separator: "|", maxSplits: 1).first.map(String.init) ?? statusID
        if uri.hasPrefix("at://") {
            return String(uri.split(separator: "/").last ?? Substring(uri))
        }
        if let range = uri.range(of: "/post/") {
            return String(uri[range.upperBound...])
        }
        return uri
    }
}

enum SkeetShareError: LocalizedError {
    case renderFailed
    case pasteboardFailed

    var errorDescription: String? {
        switch self {
        case .renderFailed:
            return "Couldn’t create the Skeet screenshot."
        case .pasteboardFailed:
            return "The screenshot was created but couldn’t be copied."
        }
    }
}

@MainActor
enum SkeetShare {
    static func copyLink(for skeet: Skeet, domain: String) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(
            SkeetLinkSettings.link(for: skeet, domain: domain),
            forType: .string
        )
    }

    static func copyScreenshot(for skeet: Skeet, model: AppModel) async {
        model.showToast("Preparing Skeet screenshot…", duration: 30)
        do {
            let png = try await screenshotPNG(for: skeet)
            let pasteboard = NSPasteboard.general
            pasteboard.clearContents()

            let image = NSImage(data: png)
            let wrotePNG = pasteboard.setData(png, forType: .png)
            let wroteTIFF = image?.tiffRepresentation.map {
                pasteboard.setData($0, forType: .tiff)
            } ?? false
            guard wrotePNG || wroteTIFF else {
                throw SkeetShareError.pasteboardFailed
            }
            model.showToast("Skeet screenshot copied")
        } catch {
            NSLog("Sunset screenshot failed: \(error.localizedDescription)")
            model.showToast(error.localizedDescription)
        }
    }

    static func screenshotPNG(for skeet: Skeet) async throws -> Data {
        let media = Array(skeet.media.prefix(4))
        let quotedMediaItems = Array((skeet.quotedSkeet?.media ?? []).prefix(4))
        async let avatarData = loadImageData(
            highResolutionAvatarURL(skeet.author.avatarURL)
        )
        async let quotedAvatarData = loadImageData(
            highResolutionAvatarURL(skeet.quotedSkeet?.authorAvatarURL)
        )
        async let mediaData = loadMediaData(media)
        async let quotedMediaData = loadMediaData(quotedMediaItems)
        let loadedAvatarData = await avatarData
        let loadedQuotedAvatarData = await quotedAvatarData
        let loadedMediaData = await mediaData
        let loadedQuotedMediaData = await quotedMediaData
        let logo = bundledLogo()
        let avatar = loadedAvatarData.flatMap { NSImage(data: $0) }
        let quotedAvatar = loadedQuotedAvatarData.flatMap { NSImage(data: $0) }
        var screenshotMedia: [ScreenshotMedia] = []
        for (item, data) in zip(media, loadedMediaData) {
            screenshotMedia.append(
                ScreenshotMedia(
                    media: item,
                    image: data.flatMap { NSImage(data: $0) }
                )
            )
        }
        var screenshotQuotedMedia: [ScreenshotMedia] = []
        for (item, data) in zip(quotedMediaItems, loadedQuotedMediaData) {
            screenshotQuotedMedia.append(
                ScreenshotMedia(
                    media: item,
                    image: data.flatMap { NSImage(data: $0) }
                )
            )
        }

        let isDark = NSApp.effectiveAppearance
            .bestMatch(from: [.darkAqua, .aqua]) == .darkAqua

        let content = SkeetScreenshotView(
            skeet: skeet,
            avatar: avatar,
            media: screenshotMedia,
            quotedMedia: screenshotQuotedMedia,
            quotedAvatar: quotedAvatar,
            logo: logo,
            isDark: isDark
        )
        .frame(width: SkeetScreenshotView.width)
        .environment(\.colorScheme, isDark ? .dark : .light)

        let renderer = ImageRenderer(content: content)
        renderer.scale = 2

        guard let image = renderImage(using: renderer),
              let png = pngData(from: image) else {
            throw SkeetShareError.renderFailed
        }
        return png
    }

    /// ImageRenderer's `nsImage` can return nil for complex SwiftUI trees. Drawing
    /// through its render closure gives a real bitmap and makes failures visible.
    private static func renderImage<Content: View>(
        using renderer: ImageRenderer<Content>
    ) -> NSImage? {
        if let image = renderer.nsImage {
            return image
        }

        var rendered: NSImage?

        renderer.render { size, draw in
            guard size.width > 0, size.height > 0 else { return }
            let scale = max(renderer.scale, 1)
            let pixelWidth = Int(ceil(size.width * scale))
            let pixelHeight = Int(ceil(size.height * scale))
            guard let context = CGContext(
                data: nil,
                width: pixelWidth,
                height: pixelHeight,
                bitsPerComponent: 8,
                bytesPerRow: 0,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) else {
                return
            }

            context.scaleBy(x: scale, y: scale)
            draw(context)
            guard let cgImage = context.makeImage() else { return }
            rendered = NSImage(cgImage: cgImage, size: size)
        }

        return rendered
    }

    private static func pngData(from image: NSImage) -> Data? {
        if let tiff = image.tiffRepresentation,
           let bitmap = NSBitmapImageRep(data: tiff),
           let png = bitmap.representation(using: .png, properties: [:]) {
            return png
        }

        var rect = NSRect(origin: .zero, size: image.size)
        guard let cgImage = image.cgImage(
            forProposedRect: &rect,
            context: nil,
            hints: nil
        ) else {
            return nil
        }
        let bitmap = NSBitmapImageRep(cgImage: cgImage)
        bitmap.size = image.size
        return bitmap.representation(using: .png, properties: [:])
    }

    private static func loadMediaData(_ media: [Media]) async -> [Data?] {
        let urls = media.map { highResolutionMediaURL($0.url) }
        return await withTaskGroup(of: (Int, Data?).self) { group in
            for (index, url) in urls.enumerated() {
                group.addTask {
                    (index, await loadImageData(url))
                }
            }

            var results = Array<Data?>(repeating: nil, count: urls.count)
            for await (index, data) in group {
                results[index] = data
            }
            return results
        }
    }

    nonisolated private static func loadImageData(_ url: URL?) async -> Data? {
        guard let url else { return nil }
        var request = URLRequest(url: url)
        request.timeoutInterval = 8

        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            if let http = response as? HTTPURLResponse,
               !(200..<300).contains(http.statusCode) {
                return nil
            }
            return data
        } catch {
            return nil
        }
    }

    private static func bundledLogo() -> NSImage? {
        if let url = Bundle.main.url(forResource: "AppLogo", withExtension: "png"),
           let image = NSImage(contentsOf: url) {
            return image
        }
        if let url = Bundle.main.url(forResource: "AppIcon", withExtension: "icns"),
           let image = NSImage(contentsOf: url) {
            return image
        }
        return NSApp.applicationIconImage
    }

    private static func highResolutionAvatarURL(_ url: URL?) -> URL? {
        // Bluesky's CDN already returns a sized avatar.
        url
    }

    private static func highResolutionMediaURL(_ url: URL?) -> URL? {
        // Bluesky's feed view already returns a full-size image URL.
        url
    }
}
