import AppKit
import SwiftUI

/// In-memory cache for avatars, photos, and video thumbnails. Returning to a
/// timeline reuses the decoded image instead of showing a placeholder again.
enum ImageCache {
    private static let cache: NSCache<NSURL, NSImage> = {
        let cache = NSCache<NSURL, NSImage>()
        cache.countLimit = 400
        cache.totalCostLimit = 256 * 1024 * 1024
        return cache
    }()

    static func image(for url: URL) -> NSImage? {
        cache.object(forKey: url as NSURL)
    }

    static func insert(_ image: NSImage, for url: URL) {
        let cost = max(1, Int(image.size.width * image.size.height * 4))
        cache.setObject(image, forKey: url as NSURL, cost: cost)
    }
}

/// `NSImage` is main-thread oriented, but a decoded instance is immutable.
/// This wrapper lets the loader pass it back from its actor.
struct SendableImage: @unchecked Sendable {
    let image: NSImage
}

/// Deduplicates concurrent downloads for the same URL and stores the decoded
/// image in `ImageCache`. Decoding runs off the main actor.
actor ImageLoader {
    static let shared = ImageLoader()
    private var inFlight: [URL: Task<SendableImage?, Never>] = [:]

    func image(for url: URL) async -> SendableImage? {
        if let cached = ImageCache.image(for: url) {
            return SendableImage(image: cached)
        }
        if let task = inFlight[url] {
            return await task.value
        }

        let task = Task<SendableImage?, Never> {
            var request = URLRequest(
                url: url,
                cachePolicy: .returnCacheDataElseLoad,
                timeoutInterval: 30
            )
            request.setValue("image/*", forHTTPHeaderField: "Accept")
            do {
                let (data, _) = try await URLSession.shared.data(for: request)
                guard let image = NSImage(data: data) else { return nil }
                ImageCache.insert(image, for: url)
                return SendableImage(image: image)
            } catch {
                return nil
            }
        }
        inFlight[url] = task
        let image = await task.value
        inFlight[url] = nil
        return image
    }
}

/// Drop-in replacement for `AsyncImage` that paints a cached image on the very
/// first render and reuses it across view rebuilds.
struct CachedAsyncImage<Content: View>: View {
    let url: URL?
    private let content: (AsyncImagePhase) -> Content

    @State private var phase: AsyncImagePhase

    init(
        url: URL?,
        @ViewBuilder content: @escaping (AsyncImagePhase) -> Content
    ) {
        self.url = url
        self.content = content
        if let url, let image = ImageCache.image(for: url) {
            _phase = State(initialValue: .success(Image(nsImage: image)))
        } else {
            _phase = State(initialValue: .empty)
        }
    }

    var body: some View {
        content(phase)
            .onChange(of: url) { _, newURL in
                if let newURL, let cached = ImageCache.image(for: newURL) {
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
                if let cached = ImageCache.image(for: url) {
                    phase = .success(Image(nsImage: cached))
                    return
                }
                phase = .empty
                if let loaded = await ImageLoader.shared.image(for: url) {
                    guard !Task.isCancelled else { return }
                    phase = .success(Image(nsImage: loaded.image))
                } else if !Task.isCancelled {
                    phase = .failure(URLError(.cannotLoadFromNetwork))
                }
            }
    }
}
