import AppKit
import ImageIO
import SwiftUI

/// In-memory cache for avatars, photos, and video thumbnails. Returning to a
/// timeline reuses the decoded image instead of showing a placeholder again.
enum ImageCache {
    private static let cache: NSCache<NSString, NSImage> = {
        let cache = NSCache<NSString, NSImage>()
        cache.countLimit = 400
        cache.totalCostLimit = 256 * 1024 * 1024
        return cache
    }()

    /// Downsampled copies are cached apart from the full-size image.
    private static func key(for url: URL, maxPixelSize: CGFloat?) -> NSString {
        guard let maxPixelSize else { return url.absoluteString as NSString }
        return "\(url.absoluteString)#\(Int(maxPixelSize))" as NSString
    }

    static func image(for url: URL, maxPixelSize: CGFloat? = nil) -> NSImage? {
        cache.object(forKey: key(for: url, maxPixelSize: maxPixelSize))
    }

    static func insert(_ image: NSImage, for url: URL, maxPixelSize: CGFloat? = nil, cost: Int) {
        cache.setObject(image, forKey: key(for: url, maxPixelSize: maxPixelSize), cost: max(1, cost))
    }

    /// Ensures the shared URL cache is big enough for timeline images. The
    /// default is a few MB, so most photos were never stored on disk and were
    /// downloaded again after every relaunch. CDN image URLs are immutable.
    static func configureURLCache() {
        let directory = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first?
            .appendingPathComponent("Sunset/URLCache", isDirectory: true)
        URLCache.shared = URLCache(
            memoryCapacity: 32 * 1024 * 1024,
            diskCapacity: 512 * 1024 * 1024,
            directory: directory
        )
    }
}

/// `NSImage` is main-thread oriented, but a decoded instance is immutable.
/// This wrapper lets the loader pass it back from its actor.
struct SendableImage: @unchecked Sendable {
    let image: NSImage
}

/// Deduplicates concurrent downloads for the same URL and stores the decoded
/// image in `ImageCache`. Download and decoding run off the main actor.
actor ImageLoader {
    static let shared = ImageLoader()

    private struct RequestKey: Hashable {
        let url: URL
        let maxPixelSize: CGFloat?
    }

    private var inFlight: [RequestKey: Task<SendableImage?, Never>] = [:]

    /// - Parameter maxPixelSize: Longest side to decode to. Pass it for small
    ///   renderings like avatars so a 1000 px original isn't decoded and kept
    ///   in memory for a 46 pt circle. Nil decodes at full size.
    func image(for url: URL, maxPixelSize: CGFloat? = nil) async -> SendableImage? {
        if let cached = ImageCache.image(for: url, maxPixelSize: maxPixelSize) {
            return SendableImage(image: cached)
        }
        let key = RequestKey(url: url, maxPixelSize: maxPixelSize)
        if let task = inFlight[key] {
            return await task.value
        }

        let task = Task<SendableImage?, Never>.detached(priority: .userInitiated) {
            var request = URLRequest(
                url: url,
                cachePolicy: .returnCacheDataElseLoad,
                timeoutInterval: 30
            )
            request.setValue("image/*", forHTTPHeaderField: "Accept")
            do {
                let (data, _) = try await URLSession.shared.data(for: request)
                guard let decoded = DecodedImage.make(from: data, maxPixelSize: maxPixelSize) else {
                    return nil
                }
                ImageCache.insert(decoded.image, for: url, maxPixelSize: maxPixelSize, cost: decoded.cost)
                return SendableImage(image: decoded.image)
            } catch {
                return nil
            }
        }
        inFlight[key] = task
        let image = await task.value
        inFlight[key] = nil
        return image
    }
}

/// Decodes image data into pixels right away. `NSImage(data:)` only parses
/// the header and decodes lazily on first draw, which happens on the main
/// thread in the middle of scrolling.
private enum DecodedImage {
    static func make(from data: Data, maxPixelSize: CGFloat?) -> (image: NSImage, cost: Int)? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else {
            return lazyFallback(data)
        }
        // Animated images keep every frame through NSImage.
        guard CGImageSourceGetCount(source) == 1 else {
            return lazyFallback(data)
        }

        let cgImage: CGImage?
        if let maxPixelSize, maxPixelSize > 0 {
            let options: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceShouldCacheImmediately: true,
                kCGImageSourceThumbnailMaxPixelSize: Int(maxPixelSize.rounded(.up))
            ]
            cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
        } else {
            let options: [CFString: Any] = [kCGImageSourceShouldCacheImmediately: true]
            cgImage = CGImageSourceCreateImageAtIndex(source, 0, options as CFDictionary)
        }
        guard let cgImage else { return lazyFallback(data) }

        let size = pointSize(of: cgImage, source: source, downsampled: maxPixelSize != nil)
        let image = NSImage(cgImage: cgImage, size: size)
        return (image, cgImage.bytesPerRow * cgImage.height)
    }

    /// Matches `NSImage(data:)`, which sizes images from their DPI, so views
    /// that read `image.size` lay out the same as before.
    private static func pointSize(of image: CGImage, source: CGImageSource, downsampled: Bool) -> NSSize {
        let pixels = NSSize(width: image.width, height: image.height)
        guard !downsampled,
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let dpiWidth = (properties[kCGImagePropertyDPIWidth] as? NSNumber)?.doubleValue,
              let dpiHeight = (properties[kCGImagePropertyDPIHeight] as? NSNumber)?.doubleValue,
              dpiWidth > 0, dpiHeight > 0 else {
            return pixels
        }
        return NSSize(
            width: pixels.width * 72 / dpiWidth,
            height: pixels.height * 72 / dpiHeight
        )
    }

    private static func lazyFallback(_ data: Data) -> (image: NSImage, cost: Int)? {
        guard let image = NSImage(data: data) else { return nil }
        return (image, max(1, Int(image.size.width * image.size.height * 4)))
    }
}

/// Drop-in replacement for `AsyncImage` that paints a cached image on the very
/// first render and reuses it across view rebuilds.
struct CachedAsyncImage<Content: View>: View {
    let url: URL?
    let maxPixelSize: CGFloat?
    private let content: (AsyncImagePhase) -> Content

    @State private var phase: AsyncImagePhase

    init(
        url: URL?,
        maxPixelSize: CGFloat? = nil,
        @ViewBuilder content: @escaping (AsyncImagePhase) -> Content
    ) {
        self.url = url
        self.maxPixelSize = maxPixelSize
        self.content = content
        if let url, let image = ImageCache.image(for: url, maxPixelSize: maxPixelSize) {
            _phase = State(initialValue: .success(Image(nsImage: image)))
        } else {
            _phase = State(initialValue: .empty)
        }
    }

    var body: some View {
        content(phase)
            // @State keeps the old phase when the URL changes on the same
            // view, so swap in a cached image in the same update instead of
            // showing the previous one until the task runs.
            .onChange(of: url) { _, newURL in
                if let newURL, let cached = ImageCache.image(for: newURL, maxPixelSize: maxPixelSize) {
                    phase = .success(Image(nsImage: cached))
                } else {
                    phase = .empty
                }
            }
            .task(id: url) {
                guard let url else {
                    phase = .empty
                    return
                }
                if let cached = ImageCache.image(for: url, maxPixelSize: maxPixelSize) {
                    phase = .success(Image(nsImage: cached))
                    return
                }
                phase = .empty
                if let loaded = await ImageLoader.shared.image(for: url, maxPixelSize: maxPixelSize) {
                    guard !Task.isCancelled else { return }
                    phase = .success(Image(nsImage: loaded.image))
                } else if !Task.isCancelled {
                    phase = .failure(URLError(.cannotLoadFromNetwork))
                }
            }
    }
}

/// Bluesky's CDN serves a small avatar variant. Rows draw avatars at 46 pt,
/// so the full-size original (about 1000 px) is wasted bandwidth and memory.
enum AvatarURL {
    static func thumbnail(for url: URL) -> URL {
        guard url.host == "cdn.bsky.app",
              url.path.hasPrefix("/img/avatar/") else {
            return url
        }
        let path = "/img/avatar_thumbnail/" + url.path.dropFirst("/img/avatar/".count)
        var components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        components?.path = path
        return components?.url ?? url
    }
}
