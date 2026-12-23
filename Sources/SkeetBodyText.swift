import SwiftUI

enum SkeetTextLink {
    static let profileScheme = "sunset-profile"
    static let searchScheme = "sunset-search"

    static func profileURL(handle: String) -> URL? {
        let normalized = handle.trimmingCharacters(in: CharacterSet(charactersIn: "@"))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalized.isEmpty else { return nil }
        var components = URLComponents()
        components.scheme = profileScheme
        components.host = "user"
        components.path = "/\(normalized)"
        return components.url
    }

    static func handle(from url: URL) -> String? {
        guard url.scheme == profileScheme else { return nil }
        let handle = url.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        return handle.isEmpty ? nil : handle
    }

    static func searchURL(query: String) -> URL? {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        var components = URLComponents()
        components.scheme = searchScheme
        components.host = "search"
        components.queryItems = [URLQueryItem(name: "q", value: trimmed)]
        return components.url
    }

    static func searchQuery(from url: URL) -> String? {
        guard url.scheme == searchScheme else { return nil }
        if let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
           let query = components.queryItems?.first(where: { $0.name == "q" })?.value?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !query.isEmpty {
            return query
        }
        // Fallback, treat the path or host remainder as a hashtag token.
        let fallback = url.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        if !fallback.isEmpty {
            let decoded = fallback.removingPercentEncoding ?? fallback
            return decoded.hasPrefix("#") ? decoded : "#\(decoded)"
        }
        return nil
    }

    static func attributedString(
        from text: String,
        linkFacets: [SkeetLinkFacet] = []
    ) -> AttributedString {
        // Styling runs three regex passes. Rows are rebuilt while scrolling
        // and on refresh, so reuse the result for the same text and facets.
        let key = StyledTextKey(text: text, linkFacets: linkFacets)
        if let cached = styledTextCache.object(forKey: key) {
            return cached.value
        }
        var attributed = AttributedString(text)
        applyLinks(to: &attributed, in: text, linkFacets: linkFacets)
        styledTextCache.setObject(StyledTextValue(attributed), forKey: key)
        return attributed
    }

    private final class StyledTextKey: NSObject {
        let text: String
        let linkFacets: [SkeetLinkFacet]

        init(text: String, linkFacets: [SkeetLinkFacet]) {
            self.text = text
            self.linkFacets = linkFacets
        }

        override var hash: Int {
            var hasher = Hasher()
            hasher.combine(text)
            hasher.combine(linkFacets)
            return hasher.finalize()
        }

        override func isEqual(_ object: Any?) -> Bool {
            guard let other = object as? StyledTextKey else { return false }
            return text == other.text && linkFacets == other.linkFacets
        }
    }

    private final class StyledTextValue {
        let value: AttributedString
        init(_ value: AttributedString) { self.value = value }
    }

    /// NSCache is thread-safe and drops entries under memory pressure.
    private static let styledTextCache: NSCache<StyledTextKey, StyledTextValue> = {
        let cache = NSCache<StyledTextKey, StyledTextValue>()
        cache.countLimit = 2_000
        return cache
    }()

    private static let urlRegex = try? NSRegularExpression(
        pattern: #"(?i)\b((?:https?://|www\.)[^\s<>"']+)"#
    )

    private static let mentionRegex = try? NSRegularExpression(
        pattern: #"(?<![\w.@-])@([A-Za-z0-9](?:[A-Za-z0-9-]{0,62}[A-Za-z0-9])?(?:\.[A-Za-z0-9](?:[A-Za-z0-9-]{0,62}[A-Za-z0-9])?)*)"#
    )

    private static let hashtagRegex = try? NSRegularExpression(
        pattern: #"(?<![&\p{L}\p{N}_])#([\p{L}\p{N}_]+)"#
    )

    private static func applyLinks(
        to attributed: inout AttributedString,
        in text: String,
        linkFacets: [SkeetLinkFacet]
    ) {
        let nsText = text as NSString
        let fullRange = NSRange(location: 0, length: nsText.length)

        // Facet links carry the full URL when Bluesky shortens the visible text.
        for facet in linkFacets {
            guard let stringRange = range(for: facet, in: text),
                  let attrRange = Range(stringRange, in: attributed) else { continue }
            attributed[attrRange].link = facet.url
        }

        // URLs next, so later passes skip text already linked.
        if let regex = urlRegex {
            for match in regex.matches(in: text, range: fullRange).reversed() {
                guard match.numberOfRanges >= 2 else { continue }
                var range = match.range(at: 1)
                var matched = nsText.substring(with: range)
                let trimmed = trimTrailingPunctuation(matched)
                if trimmed.count != matched.count {
                    let delta = matched.count - trimmed.count
                    range.length -= delta
                    matched = trimmed
                }
                guard range.length > 0,
                      let stringRange = Range(range, in: text),
                      let attrRange = Range(stringRange, in: attributed),
                      let url = normalizedWebURL(from: matched) else { continue }
                if attributed[attrRange].link == nil {
                    attributed[attrRange].link = url
                }
            }
        }

        // Bluesky handles can contain dots and hyphens. The lookbehind avoids
        // email-like matches.
        if let regex = mentionRegex {
            for match in regex.matches(in: text, range: fullRange).reversed() {
                guard match.numberOfRanges >= 2 else { continue }
                let handleRange = match.range(at: 1)
                let handle = nsText.substring(with: handleRange)
                let fullMatchRange = match.range(at: 0)
                guard let stringRange = Range(fullMatchRange, in: text),
                      let attrRange = Range(stringRange, in: attributed),
                      let url = profileURL(handle: handle) else { continue }
                if attributed[attrRange].link == nil {
                    attributed[attrRange].link = url
                }
            }
        }

        // Hashtags open Explore search with the tag prefilled. Text already
        // linked is left alone.
        if let regex = hashtagRegex {
            for match in regex.matches(in: text, range: fullRange).reversed() {
                guard match.numberOfRanges >= 2 else { continue }
                let tag = nsText.substring(with: match.range(at: 1))
                let fullMatchRange = match.range(at: 0)
                guard let stringRange = Range(fullMatchRange, in: text),
                      let attrRange = Range(stringRange, in: attributed),
                      let url = searchURL(query: "#\(tag)") else { continue }
                if attributed[attrRange].link == nil {
                    attributed[attrRange].link = url
                }
            }
        }
    }

    private static func range(for facet: SkeetLinkFacet, in text: String) -> Range<String.Index>? {
        let utf8 = text.utf8
        guard facet.start >= 0,
              facet.end > facet.start,
              facet.end <= utf8.count,
              let startUTF8 = utf8.index(
                utf8.startIndex,
                offsetBy: facet.start,
                limitedBy: utf8.endIndex
              ),
              let endUTF8 = utf8.index(
                utf8.startIndex,
                offsetBy: facet.end,
                limitedBy: utf8.endIndex
              ),
              let start = String.Index(startUTF8, within: text),
              let end = String.Index(endUTF8, within: text) else {
            return nil
        }
        return start..<end
    }

    private static func normalizedWebURL(from raw: String) -> URL? {
        let string: String
        if raw.lowercased().hasPrefix("http://") || raw.lowercased().hasPrefix("https://") {
            string = raw
        } else {
            string = "https://\(raw)"
        }
        return URL(string: string)
    }

    private static func trimTrailingPunctuation(_ string: String) -> String {
        var result = string
        let trailing = CharacterSet(charactersIn: ".,!?:;)'\"")
        while let scalar = result.unicodeScalars.last, trailing.contains(scalar) {
            // Don't trim ')' when there are more '(' inside.
            if scalar == ")" {
                let opens = result.filter { $0 == "(" }.count
                let closes = result.filter { $0 == ")" }.count
                if closes <= opens { break }
            }
            result.removeLast()
        }
        return result
    }
}

struct SkeetBodyText: View {
    let text: String
    var font: Font = Theme.inter(15)
    var color: Color = Theme.textPrimary
    var lineSpacing: CGFloat = 2
    var lineLimit: Int? = nil
    var linkFacets: [SkeetLinkFacet] = []

    private var styledText: some View {
        Text(SkeetTextLink.attributedString(from: text, linkFacets: linkFacets))
            .font(font)
            .foregroundColor(color)
            .lineSpacing(lineSpacing)
            .lineLimit(lineLimit)
            .fixedSize(horizontal: false, vertical: true)
            .tint(Theme.accent)
    }

    private var linkHelp: String? {
        let byteCount = text.utf8.count
        let urls = linkFacets
            .filter { $0.start >= 0 && $0.end > $0.start && $0.end <= byteCount }
            .map(\.url.absoluteString)
        return urls.isEmpty ? nil : urls.joined(separator: "\n")
    }

    var body: some View {
        if let linkHelp {
            styledText.help(linkHelp)
        } else {
            styledText
        }
    }
}

extension View {
    /// Handles profile mentions and hashtag searches inside skeets, and sends
    /// normal URLs to the system.
    func handleSkeetProfileLinks(model: AppModel) -> some View {
        environment(\.openURL, OpenURLAction { url in
            if let handle = SkeetTextLink.handle(from: url) {
                Task { @MainActor in
                    model.openProfile(handle: handle)
                }
                return .handled
            }
            if let query = SkeetTextLink.searchQuery(from: url) {
                Task { @MainActor in
                    model.openSearch(query: query)
                }
                return .handled
            }
            return .systemAction
        })
    }
}
