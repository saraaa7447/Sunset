import Foundation

enum MuteFilterKind: String, CaseIterable, Codable, Identifiable {
    case keyword
    case hashtag
    case account
    case domain
    case thread
    case hiddenPost

    var id: String { rawValue }

    var title: String {
        switch self {
        case .keyword: return "Keyword"
        case .hashtag: return "Hashtag"
        case .account: return "Account"
        case .domain: return "Domain"
        case .thread: return "Thread"
        case .hiddenPost: return "Post"
        }
    }

    var placeholder: String {
        switch self {
        case .keyword: return "word or phrase"
        case .hashtag: return "#example"
        case .account: return "@handle"
        case .domain: return "example.com"
        case .thread: return "Skeet link or ID"
        case .hiddenPost: return "Skeet link or ID"
        }
    }

    var symbolName: String {
        switch self {
        case .keyword: return "textformat"
        case .hashtag: return "number"
        case .account: return "person"
        case .domain: return "link"
        case .thread: return "bubble.right"
        case .hiddenPost: return "eye.slash"
        }
    }
}

enum MuteDuration: String, CaseIterable, Identifiable {
    case forever
    case day
    case week
    case month

    var id: String { rawValue }

    var title: String {
        switch self {
        case .forever: return "Forever"
        case .day: return "24 hours"
        case .week: return "7 days"
        case .month: return "30 days"
        }
    }

    func expiration(from date: Date = Date()) -> Date? {
        switch self {
        case .forever:
            return nil
        case .day:
            return date.addingTimeInterval(86_400)
        case .week:
            return date.addingTimeInterval(604_800)
        case .month:
            return date.addingTimeInterval(2_592_000)
        }
    }
}

struct MuteFilter: Identifiable, Codable, Hashable {
    let id: UUID
    let kind: MuteFilterKind
    let value: String
    var createdAt: Date
    var expiresAt: Date?

    var isExpired: Bool {
        guard let expiresAt else { return false }
        return expiresAt <= Date()
    }

    var displayValue: String {
        switch kind {
        case .hashtag: return "#\(value)"
        case .account: return "@\(value)"
        default: return value
        }
    }

    var expirationLabel: String {
        guard let expiresAt else { return "Forever" }
        if isExpired { return "Expired" }
        return "Until \(AppFormatters.mediumDateTime.string(from: expiresAt))"
    }
}

/// Hides matching skeets in timelines, profiles, search, and notifications.
/// These rules are local to this installation and are not sent to Bluesky.
@MainActor
final class MuteFilterStore: ObservableObject {
    static let shared = MuteFilterStore()

    @Published private(set) var filters: [MuteFilter] = []

    private let defaultsKey = "Sunset.muteFilters"

    private init() {
        load()
    }

    var activeFilters: [MuteFilter] {
        filters.filter { !$0.isExpired }
    }

    var hasActiveFilters: Bool {
        !activeFilters.isEmpty
    }

    @discardableResult
    func add(
        kind: MuteFilterKind,
        value rawValue: String,
        expiresAt: Date? = nil
    ) -> Bool {
        let value = Self.normalized(rawValue, for: kind)
        guard !value.isEmpty else { return false }

        if let index = filters.firstIndex(where: {
            $0.kind == kind && $0.value == value
        }) {
            filters[index].expiresAt = expiresAt
            filters[index].createdAt = Date()
            persist()
            return true
        }

        filters.append(
            MuteFilter(
                id: UUID(),
                kind: kind,
                value: value,
                createdAt: Date(),
                expiresAt: expiresAt
            )
        )
        persist()
        return true
    }

    func remove(_ filter: MuteFilter) {
        filters.removeAll { $0.id == filter.id }
        persist()
    }

    func removeExpired() {
        filters.removeAll { $0.isExpired }
        persist()
    }

    func clear() {
        filters.removeAll()
        persist()
    }

    func isMuted(_ skeet: Skeet) -> Bool {
        let active = activeFilters
        guard !active.isEmpty else { return false }
        return isMuted(
            skeet,
            active: active,
            needsHashtags: active.contains { $0.kind == .hashtag },
            needsDomains: active.contains { $0.kind == .domain }
        )
    }

    private func isMuted(
        _ skeet: Skeet,
        active: [MuteFilter],
        needsHashtags: Bool,
        needsDomains: Bool
    ) -> Bool {
        let text = skeet.text
        let lowered = text.lowercased()
        let hashtags = needsHashtags ? Set(Self.hashtags(in: text)) : []
        let domains = needsDomains ? Set(Self.domains(in: text, linkURL: skeet.linkURL)) : []

        for filter in active {
            switch filter.kind {
            case .keyword:
                if lowered.range(
                    of: filter.value,
                    options: [.caseInsensitive, .diacriticInsensitive]
                ) != nil {
                    return true
                }
            case .hashtag:
                if hashtags.contains(filter.value) {
                    return true
                }
            case .account:
                if skeet.author.handle.caseInsensitiveCompare(filter.value)
                    == .orderedSame {
                    return true
                }
            case .domain:
                if domains.contains(where: {
                    $0 == filter.value || $0.hasSuffix(".\(filter.value)")
                }) {
                    return true
                }
            case .thread:
                // The muted post, any reply under the same root, and direct
                // replies to it (older cached posts have no root ID).
                let ref = filter.value
                if Self.post(skeet.id, matches: ref)
                    || Self.post(skeet.statusID, matches: ref)
                    || Self.post(skeet.replyRootID, matches: ref)
                    || Self.post(skeet.replyToID, matches: ref) {
                    return true
                }
            case .hiddenPost:
                if Self.post(skeet.id, matches: filter.value)
                    || Self.post(skeet.statusID, matches: filter.value) {
                    return true
                }
            }
        }
        return false
    }

    func filtered(_ skeets: [Skeet], active: [MuteFilter]? = nil) -> [Skeet] {
        let active = active ?? activeFilters
        guard !active.isEmpty else { return skeets }

        let needsHashtags = active.contains { $0.kind == .hashtag }
        let needsDomains = active.contains { $0.kind == .domain }
        return skeets.filter { skeet in
            !isMuted(
                skeet,
                active: active,
                needsHashtags: needsHashtags,
                needsDomains: needsDomains
            )
        }
    }

    func isMuted(_ account: Account) -> Bool {
        activeFilters.contains { filter in
            filter.kind == .account
                && account.handle.caseInsensitiveCompare(filter.value) == .orderedSame
        }
    }

    func isMuted(_ notification: NotificationItem) -> Bool {
        guard hasActiveFilters else { return false }
        if isMuted(notification.actor) { return true }

        let lowered = notification.text.lowercased()
        let hashtags = Set(Self.hashtags(in: notification.text))
        let domains = Set(Self.domains(in: notification.text))

        return activeFilters.contains { filter in
            switch filter.kind {
            case .keyword:
                return lowered.range(
                    of: filter.value,
                    options: [.caseInsensitive, .diacriticInsensitive]
                ) != nil
            case .hashtag:
                return hashtags.contains(filter.value)
            case .account:
                return false
            case .domain:
                return domains.contains(where: {
                    $0 == filter.value || $0.hasSuffix(".\(filter.value)")
                })
            case .thread:
                return false
            case .hiddenPost:
                return Self.post(notification.skeetID, matches: filter.value)
                    || Self.post(notification.skeet?.statusID, matches: filter.value)
                    || Self.post(notification.skeet?.id, matches: filter.value)
            }
        }
    }

    static func hashtags(in text: String) -> [String] {
        guard let regex = hashtagRegex else { return [] }
        let range = NSRange(text.startIndex..., in: text)
        var seen = Set<String>()
        var result: [String] = []
        for match in regex.matches(in: text, range: range) {
            guard let matchRange = Range(match.range(at: 1), in: text) else {
                continue
            }
            let value = String(text[matchRange]).lowercased()
            if seen.insert(value).inserted {
                result.append(value)
            }
        }
        return result
    }

    static func domains(in text: String, linkURL: URL? = nil) -> [String] {
        var result: [String] = []
        if let host = linkURL?.host, !host.isEmpty {
            result.append(normalizedDomain(host))
        }

        if let regex = urlRegex {
            let range = NSRange(text.startIndex..., in: text)
            for match in regex.matches(in: text, range: range) {
                guard let matchRange = Range(match.range, in: text) else {
                    continue
                }
                var value = String(text[matchRange])
                while let last = value.last, ".,;:!?)]}".contains(last) {
                    value.removeLast()
                }
                if let host = URL(string: value)?.host, !host.isEmpty {
                    result.append(normalizedDomain(host))
                }
            }
        }

        var seen = Set<String>()
        return result.filter { !$0.isEmpty && seen.insert($0).inserted }
    }

    static func firstDomain(in text: String, linkURL: URL? = nil) -> String? {
        domains(in: text, linkURL: linkURL).first
    }

    static func normalizedDomain(_ rawValue: String) -> String {
        var value = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        if let scheme = value.range(of: "://") {
            value = String(value[scheme.upperBound...])
        }
        if let slash = value.firstIndex(of: "/") {
            value = String(value[..<slash])
        }
        if let colon = value.firstIndex(of: ":") {
            value = String(value[..<colon])
        }
        while value.hasPrefix("www.") {
            value.removeFirst(4)
        }
        return value.trimmingCharacters(in: CharacterSet(charactersIn: ". "))
    }

    private static func normalized(
        _ rawValue: String,
        for kind: MuteFilterKind
    ) -> String {
        var value = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
        switch kind {
        case .keyword:
            return value.lowercased()
        case .hashtag:
            while value.hasPrefix("#") {
                value.removeFirst()
            }
            return value.lowercased()
        case .account:
            while value.hasPrefix("@") {
                value.removeFirst()
            }
            return value.lowercased()
        case .domain:
            return normalizedDomain(value)
        case .thread, .hiddenPost:
            return normalizedPostReference(value)
        }
    }

    /// Thread and hidden-post filters store a bare post URI. Accepts the
    /// app's "uri|cid" IDs and post links (bsky.app or another domain using
    /// the same /profile/<actor>/post/<rkey> path).
    static func normalizedPostReference(_ raw: String) -> String {
        let value = SkeetID.uri(raw)
        if !value.hasPrefix("at://"),
           let url = URL(string: value),
           url.scheme == "https" || url.scheme == "http" {
            let parts = url.path.split(separator: "/")
            if parts.count >= 4, parts[0] == "profile", parts[2] == "post" {
                return "at://\(parts[1])/app.bsky.feed.post/\(parts[3])"
            }
        }
        return value
    }

    /// Compares a post ID ("uri" or "uri|cid") with a stored reference
    /// without allocating. A reference from a handle link
    /// (at://alice.bsky.social/...) can't be compared with DID-based URIs, so
    /// it falls back to the record key, which is unique in practice.
    static func post(_ id: String?, matches reference: String) -> Bool {
        guard let id, !id.isEmpty, !reference.isEmpty else { return false }
        if id.hasPrefix(reference) {
            let rest = id.dropFirst(reference.count)
            if rest.isEmpty || rest.first == "|" { return true }
        }
        guard reference.hasPrefix("at://"), !reference.hasPrefix("at://did:"),
              let slash = reference.lastIndex(of: "/") else {
            return false
        }
        let recordKey = reference[slash...]
        let uri = SkeetID.uri(id)
        return uri.hasSuffix(recordKey)
            && uri.contains("/app.bsky.feed.post/")
    }

    private static let hashtagRegex = try? NSRegularExpression(
        pattern: "#([\\p{L}\\p{N}_]+)"
    )

    private static let urlRegex = try? NSRegularExpression(
        pattern: #"https?://[^\s<>"']+"#
    )

    private func load() {
        guard let data = UserDefaults.standard.data(forKey: defaultsKey),
              let decoded = try? JSONDecoder().decode([MuteFilter].self, from: data) else {
            return
        }
        // Earlier versions stored "uri|cid" IDs and raw links for post
        // filters, which never matched replies. Store bare URIs instead.
        var migrated = false
        filters = decoded.map { filter in
            guard filter.kind == .thread || filter.kind == .hiddenPost else { return filter }
            let value = Self.normalizedPostReference(filter.value)
            guard value != filter.value else { return filter }
            migrated = true
            return MuteFilter(
                id: filter.id,
                kind: filter.kind,
                value: value,
                createdAt: filter.createdAt,
                expiresAt: filter.expiresAt
            )
        }
        if migrated {
            persist()
        }
    }

    private func persist() {
        guard let data = try? JSONEncoder().encode(filters) else { return }
        UserDefaults.standard.set(data, forKey: defaultsKey)
    }
}

/// Display filters shared by every main timeline. Applied after live data
/// arrives, so they do not change what Bluesky returns.
@MainActor
final class TimelineFilterStore: ObservableObject {
    static let shared = TimelineFilterStore()

    @Published var hideReskeets: Bool {
        didSet { persist() }
    }
    @Published var hideReplies: Bool {
        didSet { persist() }
    }
    @Published var mediaOnly: Bool {
        didSet { persist() }
    }
    @Published var verifiedOnly: Bool {
        didSet { persist() }
    }

    private let hideReskeetsKey = "Sunset.timeline.hideReskeets"
    private let hideRepliesKey = "Sunset.timeline.hideReplies"
    private let mediaOnlyKey = "Sunset.timeline.mediaOnly"
    private let verifiedOnlyKey = "Sunset.timeline.verifiedOnly"

    private init() {
        let defaults = UserDefaults.standard
        hideReskeets = defaults.bool(forKey: hideReskeetsKey)
        hideReplies = defaults.bool(forKey: hideRepliesKey)
        mediaOnly = defaults.bool(forKey: mediaOnlyKey)
        verifiedOnly = defaults.bool(forKey: verifiedOnlyKey)
    }

    var isActive: Bool {
        hideReskeets || hideReplies || mediaOnly || verifiedOnly
    }

    func reset() {
        hideReskeets = false
        hideReplies = false
        mediaOnly = false
        verifiedOnly = false
    }

    func allows(
        _ skeet: Skeet,
        applyReplyFilter: Bool = true,
        applyMediaFilter: Bool = true
    ) -> Bool {
        if hideReskeets && skeet.isReskeet {
            return false
        }
        if applyReplyFilter && hideReplies && skeet.replyToID != nil {
            return false
        }
        if applyMediaFilter && mediaOnly && skeet.media.isEmpty {
            return false
        }
        if verifiedOnly && !skeet.author.isVerified {
            return false
        }
        return true
    }

    private func persist() {
        let defaults = UserDefaults.standard
        defaults.set(hideReskeets, forKey: hideReskeetsKey)
        defaults.set(hideReplies, forKey: hideRepliesKey)
        defaults.set(mediaOnly, forKey: mediaOnlyKey)
        defaults.set(verifiedOnly, forKey: verifiedOnlyKey)
    }
}

struct SavedSearch: Identifiable, Codable, Hashable {
    let id: UUID
    var query: String
    let createdAt: Date
}

@MainActor
final class SavedSearchStore: ObservableObject {
    static let shared = SavedSearchStore()

    @Published private(set) var searches: [SavedSearch] = []

    private let defaultsKey = "Sunset.savedSearches"

    private init() {
        load()
    }

    func contains(_ query: String) -> Bool {
        let normalized = Self.normalized(query)
        return !normalized.isEmpty && searches.contains {
            Self.normalized($0.query) == normalized
        }
    }

    @discardableResult
    func add(_ query: String) -> Bool {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalized = Self.normalized(trimmed)
        guard !normalized.isEmpty, !contains(trimmed) else { return false }
        searches.append(
            SavedSearch(id: UUID(), query: trimmed, createdAt: Date())
        )
        persist()
        return true
    }

    @discardableResult
    func toggle(_ query: String) -> Bool {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !Self.normalized(trimmed).isEmpty else { return false }
        if let existing = searches.first(where: {
            Self.normalized($0.query) == Self.normalized(trimmed)
        }) {
            remove(existing)
            return false
        }
        return add(trimmed)
    }

    func remove(_ search: SavedSearch) {
        searches.removeAll { $0.id == search.id }
        persist()
    }

    func clear() {
        searches.removeAll()
        persist()
    }

    private static func normalized(_ query: String) -> String {
        query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    private func load() {
        guard let data = UserDefaults.standard.data(forKey: defaultsKey),
              let decoded = try? JSONDecoder().decode([SavedSearch].self, from: data) else {
            return
        }
        searches = decoded.sorted { $0.createdAt < $1.createdAt }
    }

    private func persist() {
        guard let data = try? JSONEncoder().encode(searches) else { return }
        UserDefaults.standard.set(data, forKey: defaultsKey)
    }
}

/// Stores the last visible skeet for each account and feed. Used for the local
/// "Last read" divider and to restore position.
enum ReadMarkerStore {
    private static let defaultsKey = "Sunset.readMarkers"

    static func lastRead(accountID: String, feed: String) -> String? {
        let key = markerKey(accountID: accountID, feed: feed)
        let values = UserDefaults.standard.dictionary(forKey: defaultsKey)
        return values?[key] as? String
    }

    static func setLastRead(accountID: String, feed: String, skeetID: String) {
        guard !skeetID.isEmpty else { return }
        var values = UserDefaults.standard.dictionary(forKey: defaultsKey) ?? [:]
        values[markerKey(accountID: accountID, feed: feed)] = skeetID
        UserDefaults.standard.set(values, forKey: defaultsKey)
    }

    static func clear(accountID: String, feed: String) {
        var values = UserDefaults.standard.dictionary(forKey: defaultsKey) ?? [:]
        values.removeValue(forKey: markerKey(accountID: accountID, feed: feed))
        UserDefaults.standard.set(values, forKey: defaultsKey)
    }

    static func clearAll() {
        UserDefaults.standard.removeObject(forKey: defaultsKey)
    }

    private static func markerKey(accountID: String, feed: String) -> String {
        "\(accountID)|\(feed)"
    }
}
