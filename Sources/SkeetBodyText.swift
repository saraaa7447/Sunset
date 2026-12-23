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

    /// http and https links. Mentions and hashtags use in-app URLs, which
    /// mean nothing in a status bubble.
    static func isWebLink(_ url: URL) -> Bool {
        let scheme = url.scheme?.lowercased()
        return scheme == "http" || scheme == "https"
    }

    static func hasWebLink(_ attributed: AttributedString) -> Bool {
        attributed.runs.contains { run in
            guard let link = run.link else { return false }
            return isWebLink(link)
        }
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

@MainActor
struct SkeetBodyText: View {
    let text: String
    /// Regular-weight Inter. A size rather than a `Font` so link hover can lay
    /// the text out the same way in TextKit.
    var fontSize: CGFloat = 15
    var color: Color = Theme.textPrimary
    var lineSpacing: CGFloat = 2
    var lineLimit: Int? = nil
    var linkFacets: [SkeetLinkFacet] = []

    @State private var hover = LinkHoverTracker()

    private var attributed: AttributedString {
        SkeetTextLink.attributedString(from: text, linkFacets: linkFacets)
    }

    private var styledText: some View {
        Text(attributed)
            .font(Theme.inter(fontSize))
            .foregroundColor(color)
            .lineSpacing(lineSpacing)
            .lineLimit(lineLimit)
            .fixedSize(horizontal: false, vertical: true)
            .tint(Theme.accent)
    }

    var body: some View {
        if SkeetTextLink.hasWebLink(attributed) {
            styledText
                .background(
                    GeometryReader { proxy in
                        // A plain reference, so a size change doesn't re-render.
                        Color.clear
                            .onAppear { hover.width = proxy.size.width }
                            .onChange(of: proxy.size.width) { _, width in
                                hover.width = width
                            }
                    }
                )
                .onContinuousHover { phase in
                    switch phase {
                    case .active(let point):
                        hover.update(
                            point: point,
                            attributed: attributed,
                            fontSize: fontSize,
                            lineSpacing: lineSpacing,
                            lineLimit: lineLimit
                        )
                    case .ended:
                        hover.end()
                    }
                }
                .onDisappear { hover.end() }
        } else {
            styledText
        }
    }
}

/// Finds the web link under the pointer in a `SkeetBodyText`. SwiftUI's Text
/// can't report that on macOS 14, so the same text is laid out with TextKit
/// at the same width and the pointer is mapped to a character.
final class LinkHoverTracker {
    var width: CGFloat = 0

    private var layoutKey: (text: String, width: CGFloat, size: CGFloat, limit: Int?)?
    private var hoveredLink: String?

    // Built on first hover. SwiftUI creates a tracker each time a row view
    // is initialised, so it must start out cheap.
    private lazy var container: NSTextContainer = {
        let container = NSTextContainer()
        container.lineFragmentPadding = 0
        return container
    }()
    private lazy var layoutManager: NSLayoutManager = {
        let manager = NSLayoutManager()
        manager.addTextContainer(container)
        return manager
    }()
    private lazy var storage: NSTextStorage = {
        let storage = NSTextStorage()
        storage.addLayoutManager(layoutManager)
        return storage
    }()

    @MainActor
    func update(
        point: CGPoint,
        attributed: AttributedString,
        fontSize: CGFloat,
        lineSpacing: CGFloat,
        lineLimit: Int?
    ) {
        guard width > 0 else { return }
        let plain = String(attributed.characters)
        if layoutKey?.text != plain || layoutKey?.width != width
            || layoutKey?.size != fontSize || layoutKey?.limit != lineLimit {
            let font = NSFont(name: "Inter-Regular", size: fontSize)
                ?? .systemFont(ofSize: fontSize)
            let paragraph = NSMutableParagraphStyle()
            paragraph.lineSpacing = lineSpacing
            // SwiftUI keeps every line at the font's height. TextKit grows
            // lines with emoji, which shifted the lines after them.
            let lineHeight = layoutManager.defaultLineHeight(for: font)
            paragraph.minimumLineHeight = lineHeight
            paragraph.maximumLineHeight = lineHeight
            let laidOut = NSMutableAttributedString(attributed)
            let whole = NSRange(location: 0, length: laidOut.length)
            laidOut.addAttribute(.font, value: font, range: whole)
            laidOut.addAttribute(.paragraphStyle, value: paragraph, range: whole)
            container.size = CGSize(width: width, height: .greatestFiniteMagnitude)
            container.maximumNumberOfLines = lineLimit ?? 0
            container.lineBreakMode = lineLimit == nil ? .byWordWrapping : .byTruncatingTail
            storage.setAttributedString(laidOut)
            layoutManager.ensureLayout(for: container)
            layoutKey = (plain, width, fontSize, lineLimit)
        }

        var hit: Hit?
        let glyph = layoutManager.glyphIndex(for: point, in: container)
        if glyph < layoutManager.numberOfGlyphs {
            let bounds = layoutManager.boundingRect(
                forGlyphRange: NSRange(location: glyph, length: 1),
                in: container
            )
            if bounds.insetBy(dx: -1, dy: -1).contains(point) {
                let index = layoutManager.characterIndexForGlyph(at: glyph)
                var linkRange = NSRange()
                if index < storage.length,
                   let link = storage.attribute(.link, at: index, effectiveRange: &linkRange) as? URL,
                   SkeetTextLink.isWebLink(link) {
                    hit = Hit(
                        url: link,
                        rangeStart: linkRange.location,
                        rect: linkRect(characters: linkRange, aroundGlyph: glyph)
                    )
                }
            }
        }
        set(hit, point: point)
    }

    private struct Hit {
        let url: URL
        let rangeStart: Int
        /// The link's part on the hovered line, in the text's coordinates.
        let rect: CGRect
    }

    /// A link can wrap. Use only the part on the line under the pointer, so
    /// the bubble sits right above what's being hovered.
    private func linkRect(characters: NSRange, aroundGlyph glyph: Int) -> CGRect {
        let linkGlyphs = layoutManager.glyphRange(forCharacterRange: characters, actualCharacterRange: nil)
        var lineGlyphs = NSRange()
        layoutManager.lineFragmentRect(forGlyphAt: glyph, effectiveRange: &lineGlyphs)
        let onLine = NSIntersectionRange(linkGlyphs, lineGlyphs)
        return layoutManager.boundingRect(
            forGlyphRange: onLine.length > 0 ? onLine : linkGlyphs,
            in: container
        )
    }

    @MainActor
    func end() {
        set(nil, point: .zero)
    }

    @MainActor
    private func set(_ hit: Hit?, point: CGPoint) {
        if hit != nil {
            NSCursor.pointingHand.set()
        } else if hoveredLink != nil {
            NSCursor.arrow.set()
        }
        // The same URL can appear twice in a post; key on the occurrence.
        let key = hit.map { "\($0.rangeStart)|\($0.rect.minY)|\($0.url.absoluteString)" }
        guard key != hoveredLink else { return }
        hoveredLink = key
        guard let hit else {
            LinkStatusBubble.shared.hide()
            return
        }
        // Text coordinates run top-down from the text's corner; the screen
        // runs bottom-up. The pointer is the one point known in both.
        let mouse = NSEvent.mouseLocation
        let anchor = CGRect(
            x: mouse.x + (hit.rect.minX - point.x),
            y: mouse.y - (hit.rect.maxY - point.y),
            width: hit.rect.width,
            height: hit.rect.height
        )
        LinkStatusBubble.shared.show(hit.url, above: anchor)
    }
}

/// Shows where a hovered link goes, just above the link (or below it when
/// there's no room). A child window, so it works in every window without
/// changes to their views and is never clipped by a row or scroll view.
@MainActor
final class LinkStatusBubble {
    static let shared = LinkStatusBubble()

    private var panel: NSPanel?
    private let label = NSTextField(labelWithString: "")

    private init() {}

    /// - Parameter anchor: The hovered link, in screen coordinates.
    func show(_ url: URL, above anchor: CGRect) {
        let mouse = NSEvent.mouseLocation
        guard let parent = NSApp.orderedWindows.first(where: {
            $0.isVisible && $0 !== self.panel && $0.frame.contains(mouse)
        }) else { return }

        let panel = self.panel ?? makePanel()
        self.panel = panel
        label.stringValue = url.absoluteString

        let bounds = parent.frame.insetBy(dx: 8, dy: 8)
        let maxWidth = max(120, min(520, bounds.width))
        let fitting = label.fittingSize
        let size = CGSize(width: min(fitting.width + 20, maxWidth), height: fitting.height + 8)
        let gap: CGFloat = 4

        var origin = CGPoint(x: anchor.minX, y: anchor.maxY + gap)
        // Under the title bar or off the top: put it below the link instead.
        let titleBar = parent.frame.height - parent.contentLayoutRect.height
        if origin.y + size.height > parent.frame.maxY - titleBar {
            origin.y = anchor.minY - gap - size.height
        }
        origin.x = min(max(origin.x, bounds.minX), bounds.maxX - size.width)
        origin.y = max(origin.y, bounds.minY)
        panel.setFrame(CGRect(origin: origin, size: size), display: true)

        if panel.parent !== parent {
            panel.parent?.removeChildWindow(panel)
            parent.addChildWindow(panel, ordered: .above)
        }
        panel.orderFront(nil)
    }

    func hide() {
        guard let panel else { return }
        panel.parent?.removeChildWindow(panel)
        panel.orderOut(nil)
    }

    private func makePanel() -> NSPanel {
        let panel = NSPanel(
            contentRect: .zero,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: true
        )
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.ignoresMouseEvents = true
        panel.isReleasedWhenClosed = false
        panel.level = .floating

        let background = NSVisualEffectView()
        background.material = .toolTip
        background.state = .active
        background.wantsLayer = true
        background.layer?.cornerRadius = 6
        background.layer?.masksToBounds = true

        label.font = NSFont(name: "Inter-Regular", size: 12) ?? .systemFont(ofSize: 12)
        label.textColor = .labelColor
        label.lineBreakMode = .byTruncatingMiddle
        label.maximumNumberOfLines = 1
        label.translatesAutoresizingMaskIntoConstraints = false
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        background.addSubview(label)
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: background.leadingAnchor, constant: 10),
            label.trailingAnchor.constraint(equalTo: background.trailingAnchor, constant: -10),
            label.centerYAnchor.constraint(equalTo: background.centerYAnchor),
        ])
        panel.contentView = background
        return panel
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
