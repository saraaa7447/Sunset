import Combine
import Foundation
import SwiftUI

/// Lightweight action state for one reply. The detail endpoint can return this
/// for every reply in the thread, so cached rows outside the reloaded page
/// still get fresh like, reskeet and reply counts.
struct ReplyActionState: Sendable {
    let replyCount: Int
    let replyDisabled: Bool
    let reskeetCount: Int
    let likeCount: Int
    let bookmarkCount: Int
    let isLiked: Bool
    let isReskeeted: Bool
    let isBookmarked: Bool
}

/// The app's single source of truth. Holds only data from the authenticated
/// Bluesky session through the Python bridge.
@MainActor
final class AppStore: ObservableObject {
    static let shared = AppStore()

    @Published private(set) var accounts: [Account] = []
    @Published private(set) var currentAccountIndex = 0

    @Published private(set) var homeSkeets: [Skeet] = []
    @Published private(set) var followingSkeets: [Skeet] = []
    @Published private(set) var bookmarkedSkeets: [Skeet] = []
    @Published private(set) var notifications: [NotificationItem] = []
    @Published private(set) var notificationsByFilter: [NotificationFilter: [NotificationItem]] = [:]
    @Published private(set) var unreadNotificationCount = 0
    /// Server-reported counts override locally derived counts until refreshed.
    @Published private(set) var serverUnreadNotificationCount: Int?
    @Published private(set) var serverUnreadMessageCount: Int?
    @Published private(set) var conversations: [Conversation] = []
    @Published private(set) var lists: [SunsetList] = []
    @Published private(set) var recentDMRecipients: [Account] = []

    @Published private(set) var profiles: [String: Account] = [:]
    @Published private(set) var profileSkeets: [String: [Skeet]] = [:]
    @Published private(set) var profileTabSkeets: [String: [Skeet]] = [:]
    @Published private(set) var listSkeets: [String: [Skeet]] = [:]
    @Published private(set) var skeetReplies: [String: [Skeet]] = [:]
    @Published private(set) var detailSkeets: [String: Skeet] = [:]

    /// Fast lookup for skeets already in memory. Keeps detail rows, replies,
    /// and ancestors from scanning the whole store.
    private var skeetsByID: [String: Skeet] = [:]

    private var profileFetchedAt: [String: Date] = [:]
    private var loadedConversationIDs: Set<String> = []
    private var cacheLastUsed: [String: Date] = [:]

    private struct TimelineCacheKey: Hashable {
        let source: String
        let applyReplyFilter: Bool
        let applyMediaFilter: Bool
        let muteSignature: String
        let hideReskeets: Bool
        let hideReplies: Bool
        let mediaOnly: Bool
        let verifiedOnly: Bool
    }

    private var timelineCache: [TimelineCacheKey: [Skeet]] = [:]
    private let maximumTimelineCacheEntries = 32

    private let maximumProfileCaches = 60
    private let maximumListCaches = 30
    private let maximumReplyThreads = 60
    private let maximumDetailSkeets = 300
    private let maximumSearchSkeets = 300
    private let maximumSavedSearchSkeets = 300
    private let maximumSkeetIndexEntries = 4_000

    @Published private(set) var searchAccounts: [Account] = []
    @Published private(set) var searchSkeets: [Skeet] = []
    @Published private(set) var savedSearchSkeetsByID: [UUID: [Skeet]] = [:]

    private let readNotificationKey = "Sunset.readNotificationIDs"
    private var readNotificationIDs: Set<String>
    private var filterObservers: [AnyCancellable] = []
    private var cacheObservers: [AnyCancellable] = []
    private var cacheAccountID: String?
    private var cachePersistTask: Task<Void, Never>?

    var currentAccount: Account {
        guard accounts.indices.contains(currentAccountIndex) else {
            return .placeholder
        }
        return accounts[currentAccountIndex]
    }

    var unreadMessageCount: Int {
        serverUnreadMessageCount ?? conversations.reduce(0) { $0 + $1.unreadCount }
    }

    func applyServerUnreadCounts(notifications: Int?, messages: Int?) {
        if let notifications {
            serverUnreadNotificationCount = max(0, notifications)
        }
        if let messages {
            serverUnreadMessageCount = max(0, messages)
        }
        recomputeUnreadNotificationCount()
    }

    private func recomputeUnreadNotificationCount() {
        unreadNotificationCount = serverUnreadNotificationCount
            ?? notifications.filter { !$0.isRead }.count
    }

    private init() {
        readNotificationIDs = Set(
            UserDefaults.standard.stringArray(forKey: readNotificationKey) ?? []
        )
        observeContentFilters()
        observeCacheChanges()
    }

    private func observeCacheChanges() {
        // Every change triggers a debounced snapshot write. Keeping it here
        // avoids persistence calls all over the store.
        objectWillChange
            .sink { [weak self] _ in
                self?.scheduleCachePersist()
            }
            .store(in: &cacheObservers)

        // Derived timelines depend only on the skeet collections below; mute
        // and timeline filters are part of the cache key. Clearing on every
        // store change (unread counts, conversations, profiles) made every
        // view read re-filter and re-sort whole feeds.
        let timelineInputs: [AnyPublisher<Void, Never>] = [
            $homeSkeets.map { _ in () }.eraseToAnyPublisher(),
            $followingSkeets.map { _ in () }.eraseToAnyPublisher(),
            $bookmarkedSkeets.map { _ in () }.eraseToAnyPublisher(),
            $searchSkeets.map { _ in () }.eraseToAnyPublisher(),
            $savedSearchSkeetsByID.map { _ in () }.eraseToAnyPublisher(),
            $profileSkeets.map { _ in () }.eraseToAnyPublisher(),
            $profileTabSkeets.map { _ in () }.eraseToAnyPublisher(),
            $listSkeets.map { _ in () }.eraseToAnyPublisher(),
            $skeetReplies.map { _ in () }.eraseToAnyPublisher(),
            $detailSkeets.map { _ in () }.eraseToAnyPublisher()
        ]
        Publishers.MergeMany(timelineInputs)
            .sink { [weak self] _ in
                // @Published emits before the new value is stored, and no
                // view reads in between, so the next read rebuilds.
                self?.timelineCache.removeAll(keepingCapacity: true)
            }
            .store(in: &cacheObservers)
    }

    private func observeContentFilters() {
        MuteFilterStore.shared.objectWillChange
            .sink { [weak self] _ in
                Task { @MainActor in
                    self?.objectWillChange.send()
                }
            }
            .store(in: &filterObservers)

        TimelineFilterStore.shared.objectWillChange
            .sink { [weak self] _ in
                Task { @MainActor in
                    self?.objectWillChange.send()
                }
            }
            .store(in: &filterObservers)
    }

    func homeTimeline() -> [Skeet] {
        cachedTimeline(source: "home") { homeSkeets }
    }

    func followingTimeline() -> [Skeet] {
        cachedTimeline(source: "following") { followingSkeets }
    }

    func bookmarks() -> [Skeet] {
        cachedTimeline(source: "bookmarks") { bookmarkedSkeets }
    }

    func skeets(by account: Account) -> [Skeet] {
        skeets(for: account, tab: .skeets)
    }

    func skeets(for account: Account, tab: ProfileTab) -> [Skeet] {
        let key = profileCacheKey(handle: account.handle, tab: tab)
        touchCache(tab == .skeets ? "profile" : "profile-tab", key: key)
        return cachedTimeline(
            source: "profile|\(key)",
            applyReplyFilter: tab != .replies && tab != .reskeets,
            applyMediaFilter: tab != .media
        ) {
            let skeets: [Skeet]
            if tab == .skeets {
                if let cached = profileSkeets[key] {
                    // Replies and reskeets belong in their own tabs. Filter
                    // them out here even if a cache or response includes them.
                    // A skeet by someone else can only be here as a repost,
                    // even if a cached copy lost its repost marker.
                    skeets = cached
                        .filter {
                            $0.replyToID == nil
                                && !$0.isReskeet
                                && Self.isAuthored($0, by: account)
                        }
                        .sorted { $0.date > $1.date }
                } else {
                    var seen = Set<String>()
                    var fallback: [Skeet] = []
                    let sources = homeSkeets
                        + followingSkeets
                        + bookmarkedSkeets
                        + searchSkeets
                        + savedSearchSkeetsByID.values.flatMap { $0 }
                        + profileSkeets.values.flatMap { $0 }
                        + profileTabSkeets.values.flatMap { $0 }
                        + listSkeets.values.flatMap { $0 }
                        + skeetReplies.values.flatMap { $0 }
                        + Array(detailSkeets.values)
                    for candidate in sources {
                        guard candidate.author.id == account.id,
                              candidate.replyToID == nil,
                              !candidate.isReskeet,
                              seen.insert(candidate.id).inserted else { continue }
                        fallback.append(candidate)
                    }
                    skeets = fallback.sorted { $0.date > $1.date }
                }
            } else if tab == .reskeets {
                guard let cached = profileTabSkeets[key] else { return [] }
                skeets = cached
                    .filter { $0.isReskeet || !Self.isAuthored($0, by: account) }
                    .sorted { $0.date > $1.date }
            } else {
                guard let cached = profileTabSkeets[key] else { return [] }
                skeets = cached.sorted { $0.date > $1.date }
            }
            return skeets
        }
    }

    private static func isAuthored(_ skeet: Skeet, by account: Account) -> Bool {
        if !account.id.isEmpty, !skeet.author.id.isEmpty {
            return skeet.author.id == account.id
        }
        return skeet.author.handle.caseInsensitiveCompare(account.handle) == .orderedSame
    }

    private func cachedTimeline(
        source: String,
        applyReplyFilter: Bool = true,
        applyMediaFilter: Bool = true,
        build: () -> [Skeet]
    ) -> [Skeet] {
        let activeMuteFilters = MuteFilterStore.shared.activeFilters
        let filters = TimelineFilterStore.shared
        let key = TimelineCacheKey(
            source: source,
            applyReplyFilter: applyReplyFilter,
            applyMediaFilter: applyMediaFilter,
            muteSignature: activeMuteFilters
                .map { "\($0.kind.rawValue)|\($0.value)" }
                .joined(separator: "\u{1F}"),
            hideReskeets: filters.hideReskeets,
            hideReplies: filters.hideReplies,
            mediaOnly: filters.mediaOnly,
            verifiedOnly: filters.verifiedOnly
        )
        if let cached = timelineCache[key] { return cached }

        let result = collapsedReplyContexts(
            filteredVisibleTimeline(
                build(),
                activeMuteFilters: activeMuteFilters,
                applyReplyFilter: applyReplyFilter,
                applyMediaFilter: applyMediaFilter
            )
        )
        if timelineCache.count >= maximumTimelineCacheEntries {
            timelineCache.removeAll(keepingCapacity: true)
        }
        timelineCache[key] = result
        return result
    }

    private func filteredVisibleTimeline(
        _ skeets: [Skeet],
        activeMuteFilters: [MuteFilter],
        applyReplyFilter: Bool = true,
        applyMediaFilter: Bool = true
    ) -> [Skeet] {
        let muted = MuteFilterStore.shared.filtered(
            skeets,
            active: activeMuteFilters
        )
        let filters = TimelineFilterStore.shared
        guard filters.isActive else { return muted }
        return muted.filter {
            filters.allows(
                $0,
                applyReplyFilter: applyReplyFilter,
                applyMediaFilter: applyMediaFilter
            )
        }
    }

    /// Applies the current timeline filters and reply-context collapsing to a
    /// candidate feed, without storing it. Used by staged new-skeet counts.
    func visibleSkeets(_ skeets: [Skeet]) -> [Skeet] {
        collapsedReplyContexts(
            filteredVisibleTimeline(
                skeets,
                activeMuteFilters: MuteFilterStore.shared.activeFilters
            )
        )
    }

    /// A reply already renders its parent inline. Hide the standalone parent
    /// row so the pair counts as one visible post. Replies win over their
    /// parent regardless of feed order, and a hidden reply does not hide its
    /// own parent.
    func collapsedReplyContexts(_ skeets: [Skeet]) -> [Skeet] {
        var hidden = Set<String>()
        let candidates = skeets.sorted { lhs, rhs in
            let lhsIsReply = lhs.replyContext != nil
            let rhsIsReply = rhs.replyContext != nil
            if lhsIsReply != rhsIsReply { return lhsIsReply }
            return lhs.date > rhs.date
        }
        for skeet in candidates
            where !hidden.contains(SkeetID.uri(skeet.id)) {
            if let contextID = skeet.replyContext?.statusID {
                hidden.insert(SkeetID.uri(contextID))
            }
        }
        guard !hidden.isEmpty else { return skeets }
        return skeets.filter { !hidden.contains(SkeetID.uri($0.id)) }
    }

    private func profileCacheKey(handle: String, tab: ProfileTab) -> String {
        let normalized = (handle.hasPrefix("@") ? String(handle.dropFirst()) : handle)
            .lowercased()
        return tab == .skeets ? normalized : "\(normalized)|\(tab.rawValue)"
    }

    func skeetsForList(_ name: String) -> [Skeet] {
        guard let list = lists.first(where: { $0.name == name }) else {
            return []
        }
        touchCache("list", key: list.id)
        return cachedTimeline(source: "list|\(list.id)") {
            (listSkeets[list.id] ?? []).sorted { $0.date > $1.date }
        }
    }

    /// Detail screens can be opened from a `uri|cid` status alias or from a
    /// placeholder that only knows the canonical AT URI. Keep both keys in sync
    /// so a reply list loaded under one key is still visible under the other.
    private func replyThreadKeys(for skeet: Skeet) -> [String] {
        var keys: [String] = []

        func add(_ value: String) {
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, !keys.contains(trimmed) else { return }
            keys.append(trimmed)
        }

        let canonicalID = SkeetID.uri(skeet.id)
        let canonicalStatusID = SkeetID.uri(skeet.statusID)
        add(skeet.id)
        add(skeet.statusID)
        add(canonicalID)
        add(canonicalStatusID)
        return keys
    }

    /// True once a detail request has supplied a reply list, even when that
    /// list is empty. Cache trimming removes the list independently of the
    /// detail freshness marker, so callers use this to force a reload.
    func hasReplyThread(for skeet: Skeet) -> Bool {
        replyThreadKeys(for: skeet).contains { skeetReplies[$0] != nil }
    }

    private func storedReplies(for skeet: Skeet) -> [Skeet] {
        replyThreadKeys(for: skeet).flatMap { skeetReplies[$0] ?? [] }
    }

    /// Number of cached reply rows before mute filters are applied. A post
    /// whose API reply count is positive but whose cached thread is empty is a
    /// strong sign that an earlier request returned nothing or the cache was
    /// trimmed, so detail loading treats it as stale.
    func replyThreadCount(for skeet: Skeet) -> Int {
        var seen = Set<String>()
        return storedReplies(for: skeet).reduce(into: 0) { count, reply in
            if seen.insert(reply.id).inserted {
                count += 1
            }
        }
    }

    /// Number of cached first-level replies that still exist on the server.
    /// Bluesky's `reply_count` counts direct replies, so this is the comparable
    /// number when deciding whether a thread needs its first page reconciled.
    /// Tombstoned replies are excluded so a retained deleted reply does not
    /// make every reopen look out of date.
    func replyThreadDirectCount(for skeet: Skeet) -> Int {
        let rootIDs = Set(replyThreadKeys(for: skeet).map(SkeetID.uri))
        var seen = Set<String>()
        return storedReplies(for: skeet).reduce(into: 0) { count, reply in
            guard reply.deletedAt == nil,
                  let parentID = reply.replyToID.map(SkeetID.uri),
                  rootIDs.contains(parentID) else { return }
            if seen.insert(SkeetID.uri(reply.id)).inserted {
                count += 1
            }
        }
    }

    /// Canonical IDs of the replies cached for this thread.
    func replyThreadIDs(skeetID: String) -> Set<String> {
        let root = SkeetID.uri(skeetID)
        var ids = Set<String>()
        for (key, replies) in skeetReplies where SkeetID.uri(key) == root {
            for reply in replies {
                ids.insert(SkeetID.uri(reply.id))
            }
        }
        return ids
    }

    func replies(to skeet: Skeet) -> [Skeet] {
        let threadKeys = replyThreadKeys(for: skeet)
        let rootIDs = Set(threadKeys)
        for key in threadKeys {
            touchCache("replies", key: key)
        }
        var seen = Set<String>()
        var result: [Skeet] = []

        func append(_ candidate: Skeet) {
            guard let parentID = candidate.replyToID,
                  rootIDs.contains(parentID) else { return }
            if seen.insert(candidate.id).inserted {
                result.append(candidate)
            }
        }

        // The API returns replies as a flat list. Local replies are added
        // right away, before the next detail refresh.
        for reply in storedReplies(for: skeet) where seen.insert(reply.id).inserted {
            result.append(reply)
        }

        for candidate in homeSkeets { append(candidate) }
        for candidate in followingSkeets { append(candidate) }
        for candidate in bookmarkedSkeets { append(candidate) }
        for candidate in searchSkeets { append(candidate) }
        for skeets in savedSearchSkeetsByID.values {
            for candidate in skeets { append(candidate) }
        }
        for (_, skeets) in profileSkeets {
            for candidate in skeets { append(candidate) }
        }
        for (_, skeets) in profileTabSkeets {
            for candidate in skeets { append(candidate) }
        }
        for (_, skeets) in listSkeets {
            for candidate in skeets { append(candidate) }
        }

        let sorted = result.sorted { $0.date < $1.date }
        return MuteFilterStore.shared.filtered(sorted)
    }

    func searchTimeline() -> [Skeet] {
        cachedTimeline(source: "search") { searchSkeets }
    }

    func savedSearchTimeline(_ id: UUID) -> [Skeet] {
        cachedTimeline(source: "saved-search|\(id.uuidString)") {
            savedSearchSkeetsByID[id] ?? []
        }
    }

    func setSavedSearchSkeets(_ skeets: [Skeet], for id: UUID) {
        objectWillChange.send()
        let deduped = deduplicated(skeets)
        savedSearchSkeetsByID[id] = deduped
        indexSkeets(deduped)
    }

    @discardableResult
    func appendSavedSearchSkeets(_ skeets: [Skeet], for id: UUID) -> Int {
        objectWillChange.send()
        let existing = savedSearchSkeetsByID[id] ?? []
        let merged = appendUnique(existing, skeets)
        savedSearchSkeetsByID[id] = merged.skeets
        indexSkeets(skeets)
        return merged.added
    }

    func clearSavedSearchSkeets(_ id: UUID) {
        objectWillChange.send()
        savedSearchSkeetsByID.removeValue(forKey: id)
    }

    func skeet(withID id: String) -> Skeet? {
        let canonical = SkeetID.uri(id)
        if let skeet = skeetsByID[id] ?? skeetsByID[canonical] { return skeet }
        if let skeet = detailSkeets[id] ?? detailSkeets[canonical] {
            indexSkeet(skeet)
            return skeet
        }
        if let skeet = detailSkeets.values.first(where: {
            $0.id == id || $0.id == canonical || SkeetID.uri($0.id) == canonical
            || SkeetID.uri($0.statusID) == canonical
        }) {
            indexSkeet(skeet)
            return skeet
        }

        func find<C: Swift.Collection>(_ collection: C) -> Skeet? where C.Element == Skeet {
            guard let skeet = collection.first(where: {
                $0.id == id || $0.id == canonical || SkeetID.uri($0.id) == canonical
                || SkeetID.uri($0.statusID) == canonical
            }) else { return nil }
            indexSkeet(skeet)
            return skeet
        }

        if let skeet = find(homeSkeets) { return skeet }
        if let skeet = find(followingSkeets) { return skeet }
        if let skeet = find(bookmarkedSkeets) { return skeet }
        if let skeet = find(searchSkeets) { return skeet }
        for replies in skeetReplies.values {
            if let skeet = find(replies) { return skeet }
        }
        for skeets in profileSkeets.values {
            if let skeet = find(skeets) { return skeet }
        }
        for skeets in profileTabSkeets.values {
            if let skeet = find(skeets) { return skeet }
        }
        for skeets in listSkeets.values {
            if let skeet = find(skeets) { return skeet }
        }
        return nil
    }

    func profileAccount(for handle: String) -> Account? {
        let normalized = (handle.hasPrefix("@") ? String(handle.dropFirst()) : handle)
            .lowercased()
        if let cached = profiles[normalized] {
            return cached
        }
        return accounts.first { $0.handle.lowercased() == normalized }
    }

    /// Profile screens rebuild on navigation. Skip a network load when the
    /// profile was just fetched.
    func needsProfileLoad(
        handle: String,
        tab: ProfileTab = .skeets,
        maxAge: TimeInterval = 300
    ) -> Bool {
        let key = profileCacheKey(handle: handle, tab: tab)
        // A successful load records a timestamp even when the tab returned no
        // skeets. Empty profiles still count as loaded.
        guard let fetchedAt = profileFetchedAt[key] else {
            return true
        }
        return Date().timeIntervalSince(fetchedAt) > maxAge
    }

    private func cacheUsageKey(_ namespace: String, _ key: String) -> String {
        "\(namespace)/\(key)"
    }

    private func touchCache(_ namespace: String, key: String) {
        cacheLastUsed[cacheUsageKey(namespace, key)] = Date()
    }

    private func trimCacheDictionary<Value>(
        _ dictionary: inout [String: Value],
        namespace: String,
        limit: Int
    ) {
        guard dictionary.count > limit else { return }
        let keys = Array(dictionary.keys)
        let ordered = keys.sorted { lhs, rhs in
            let left = cacheLastUsed[cacheUsageKey(namespace, lhs)] ?? .distantPast
            let right = cacheLastUsed[cacheUsageKey(namespace, rhs)] ?? .distantPast
            if left == right { return lhs < rhs }
            return left < right
        }
        for key in ordered.prefix(keys.count - limit) {
            dictionary.removeValue(forKey: key)
            cacheLastUsed.removeValue(forKey: cacheUsageKey(namespace, key))
        }
    }

    /// Cached profile, list, and detail pages help Back. Without a limit,
    /// every store update gets slower.
    private func trimDerivedCaches() {
        trimCacheDictionary(&profileSkeets, namespace: "profile", limit: maximumProfileCaches)
        trimCacheDictionary(&profileTabSkeets, namespace: "profile-tab", limit: maximumProfileCaches)
        trimCacheDictionary(&listSkeets, namespace: "list", limit: maximumListCaches)
        trimCacheDictionary(&skeetReplies, namespace: "replies", limit: maximumReplyThreads)
        trimCacheDictionary(&detailSkeets, namespace: "detail", limit: maximumDetailSkeets)
        if searchSkeets.count > maximumSearchSkeets {
            searchSkeets = Array(searchSkeets.suffix(maximumSearchSkeets))
        }
        for id in Array(savedSearchSkeetsByID.keys) {
            guard let skeets = savedSearchSkeetsByID[id],
                  skeets.count > maximumSavedSearchSkeets else { continue }
            savedSearchSkeetsByID[id] = Array(skeets.suffix(maximumSavedSearchSkeets))
        }
        if skeetsByID.count > maximumSkeetIndexEntries {
            rebuildSkeetIndex()
        }
    }

    private func indexSkeet(_ skeet: Skeet) {
        skeetsByID[skeet.id] = skeet
        let statusID = skeet.statusID
        guard !statusID.isEmpty else { return }
        skeetsByID[statusID] = skeet
        let canonicalID = statusID.components(separatedBy: "|").first ?? statusID
        if canonicalID != statusID {
            skeetsByID[canonicalID] = skeet
        }
    }

    private func indexSkeets<Collection: Swift.Collection>(_ skeets: Collection) where Collection.Element == Skeet {
        for skeet in skeets { indexSkeet(skeet) }
    }

    private func rebuildSkeetIndex() {
        skeetsByID.removeAll()
        indexSkeets(homeSkeets)
        indexSkeets(followingSkeets)
        indexSkeets(bookmarkedSkeets)
        indexSkeets(searchSkeets)
        for skeets in savedSearchSkeetsByID.values { indexSkeets(skeets) }
        for skeets in profileSkeets.values { indexSkeets(skeets) }
        for skeets in profileTabSkeets.values { indexSkeets(skeets) }
        for skeets in listSkeets.values { indexSkeets(skeets) }
        for skeets in skeetReplies.values { indexSkeets(skeets) }
        indexSkeets(detailSkeets.values)
    }

    /// Adds new data to the local SQLite archive. It is fire-and-forget and
    /// does not touch cache or merge logic.
    private func archiveIngest(accounts: [Account] = [], skeets: [Skeet] = []) {
        guard !accounts.isEmpty || !skeets.isEmpty else { return }

        var seenAccountIDs = Set<String>()
        let uniqueAccounts = accounts.filter { seenAccountIDs.insert($0.id).inserted }

        var seenSkeetIDs = Set<String>()
        let uniqueSkeets = skeets.filter { skeet in
            let canonicalID: String
            if skeet.id.hasPrefix("at://") {
                canonicalID = skeet.id
            } else {
                canonicalID = skeet.statusID.components(separatedBy: "|").first
                    ?? skeet.statusID
            }
            return seenSkeetIDs.insert(canonicalID).inserted
        }

        if !uniqueAccounts.isEmpty {
            SkeetArchiveStore.shared.upsert(accounts: uniqueAccounts)
        }
        if !uniqueSkeets.isEmpty {
            trimDerivedCaches()
            indexSkeets(uniqueSkeets)
            SkeetArchiveStore.shared.upsert(
                skeets: uniqueSkeets,
                viewerID: currentAccount.id
            )
        }
    }

    /// Result of prepending new posts to Home or Following.
    struct FeedMerge {
        let added: Int
        /// Older posts fell off the bottom because of the feed cap.
        let trimmedOlder: Bool
    }

    /// Home and Following keep at most this many posts after new ones are
    /// prepended. Without a cap they grew for the whole session, and every
    /// change re-filtered, re-sorted, and re-saved the entire feed.
    static let maximumFeedSkeets = 1_000

    /// Posts per feed written to the on-disk snapshot, which is decoded at
    /// launch. Restoring the newest page or so is enough to paint instantly.
    private let maximumPersistedFeedSkeets = 200

    private static func capped(_ skeets: [Skeet]) -> (skeets: [Skeet], trimmed: Bool) {
        guard skeets.count > maximumFeedSkeets else { return (skeets, false) }
        return (Array(skeets.prefix(maximumFeedSkeets)), true)
    }

    @discardableResult
    func mergeHomeSkeets(_ skeets: [Skeet]) -> FeedMerge {
        archiveIngest(skeets: skeets)
        let merged = prependUnique(homeSkeets, skeets)
        let capped = Self.capped(merged.skeets)
        homeSkeets = capped.skeets
        objectWillChange.send()
        return FeedMerge(added: merged.added, trimmedOlder: capped.trimmed)
    }

    @discardableResult
    func appendHomeSkeets(_ skeets: [Skeet]) -> Int {
        archiveIngest(skeets: skeets)
        let merged = appendUnique(homeSkeets, skeets)
        homeSkeets = merged.skeets
        objectWillChange.send()
        return merged.added
    }

    /// Refresh only action state on visible rows so images don't reload or
    /// rows jump. New skeets wait behind the Home chip.
    func updateExistingHomeSkeets(_ skeets: [Skeet], following: Bool) {
        guard !skeets.isEmpty else { return }
        archiveIngest(skeets: skeets)
        let byID = Dictionary(
            skeets.map { ($0.id, $0) },
            uniquingKeysWith: { first, _ in first }
        )

        func updated(_ existing: Skeet) -> Skeet {
            guard let fresh = byID[existing.id] else { return existing }
            return mergingActionState(existing, fresh)
        }

        if following {
            followingSkeets = followingSkeets.map(updated)
        } else {
            homeSkeets = homeSkeets.map(updated)
        }
        objectWillChange.send()
    }

    /// Keep seen rows where they are and update their action state. Only new
    /// rows go on top.
    private func mergePreservingExisting(
        _ existing: [Skeet],
        _ incoming: [Skeet]
    ) -> (skeets: [Skeet], added: Int) {
        let existingIDs = Set(existing.map(\.id))
        let freshByID = Dictionary(
            incoming.map { ($0.id, $0) },
            uniquingKeysWith: { first, _ in first }
        )

        var seenNew = Set<String>()
        var newSkeets: [Skeet] = []
        for skeet in incoming where !existingIDs.contains(skeet.id) {
            if seenNew.insert(skeet.id).inserted {
                newSkeets.append(skeet)
            }
        }

        let updated = existing.map { current in
            guard let fresh = freshByID[current.id] else { return current }
            return mergingActionState(current, fresh)
        }
        return (newSkeets + updated, newSkeets.count)
    }

    private func mergingActionState(_ existing: Skeet, _ fresh: Skeet) -> Skeet {
        // A skeet posted from this app may be a stand-in made before Bluesky
        // indexed it, without its images or quote. Rows are otherwise kept as
        // they are, so the stand-in stayed. Take the indexed content then,
        // keeping what belongs to the row.
        if (existing.media.isEmpty && !fresh.media.isEmpty)
            || (existing.quotedSkeet == nil && fresh.quotedSkeet != nil) {
            var healed = fresh
            healed.isReskeet = existing.isReskeet
            if healed.replyContext == nil {
                healed.replyContext = existing.replyContext
            }
            healed.deletedAt = existing.deletedAt
            healed.deletedReason = existing.deletedReason
            return healed
        }
        var merged = existing
        merged.replyCount = fresh.replyCount
        merged.replyDisabled = fresh.replyDisabled
        merged.reskeetCount = fresh.reskeetCount
        merged.likeCount = fresh.likeCount
        merged.bookmarkCount = fresh.bookmarkCount
        merged.isLiked = fresh.isLiked
        merged.isReskeeted = fresh.isReskeeted
        merged.isBookmarked = fresh.isBookmarked
        return merged
    }

    @discardableResult
    func mergeFollowingSkeets(_ skeets: [Skeet]) -> FeedMerge {
        archiveIngest(skeets: skeets)
        let merged = prependUnique(followingSkeets, skeets)
        let capped = Self.capped(merged.skeets)
        followingSkeets = capped.skeets
        objectWillChange.send()
        return FeedMerge(added: merged.added, trimmedOlder: capped.trimmed)
    }

    @discardableResult
    func appendFollowingSkeets(_ skeets: [Skeet]) -> Int {
        archiveIngest(skeets: skeets)
        let merged = appendUnique(followingSkeets, skeets)
        followingSkeets = merged.skeets
        objectWillChange.send()
        return merged.added
    }

    @discardableResult
    func mergeBookmarks(_ skeets: [Skeet]) -> Int {
        archiveIngest(skeets: skeets)
        // A refresh can show a bookmark is gone. Keep loaded pages but skip
        // rows the user unbookmarked.
        let current = bookmarkedSkeets.filter { $0.isBookmarked }
        let merged = mergePreservingExisting(current, skeets)
        bookmarkedSkeets = merged.skeets
        objectWillChange.send()
        return merged.added
    }

    @discardableResult
    func appendBookmarks(_ skeets: [Skeet]) -> Int {
        archiveIngest(skeets: skeets)
        let current = bookmarkedSkeets.filter { $0.isBookmarked }
        let merged = appendUnique(current, skeets)
        bookmarkedSkeets = merged.skeets
        objectWillChange.send()
        return merged.added
    }

    @discardableResult
    func mergeProfile(
        account: Account,
        skeets: [Skeet],
        tab: ProfileTab = .skeets
    ) -> Int {
        archiveIngest(accounts: [account], skeets: skeets)
        let profileKey = account.handle.lowercased()
        let key = profileCacheKey(handle: account.handle, tab: tab)
        touchCache(tab == .skeets ? "profile" : "profile-tab", key: key)
        profiles[profileKey] = account
        let current = tab == .skeets
            ? (profileSkeets[key] ?? [])
            : (profileTabSkeets[key] ?? [])
        let merged = mergePreservingExisting(current, skeets)
        if tab == .skeets {
            profileSkeets[key] = merged.skeets
        } else {
            profileTabSkeets[key] = merged.skeets
        }
        profileFetchedAt[key] = Date()
        if let index = accounts.firstIndex(where: { $0.id == account.id }) {
            accounts[index] = account
        }
        objectWillChange.send()
        return merged.added
    }

    @discardableResult
    func appendProfileSkeets(
        handle: String,
        skeets: [Skeet],
        tab: ProfileTab = .skeets
    ) -> Int {
        archiveIngest(skeets: skeets)
        let key = profileCacheKey(handle: handle, tab: tab)
        touchCache(tab == .skeets ? "profile" : "profile-tab", key: key)
        let current = tab == .skeets
            ? (profileSkeets[key] ?? [])
            : (profileTabSkeets[key] ?? [])
        let merged = appendUnique(current, skeets)
        if tab == .skeets {
            profileSkeets[key] = merged.skeets
        } else {
            profileTabSkeets[key] = merged.skeets
        }
        objectWillChange.send()
        return merged.added
    }

    func setLists(_ newLists: [SunsetList]) {
        lists = newLists
        objectWillChange.send()
    }

    func removeList(id: String) {
        lists.removeAll { $0.id == id }
        listSkeets.removeValue(forKey: id)
        objectWillChange.send()
    }

    @discardableResult
    func mergeListSkeets(listID: String, skeets: [Skeet]) -> Int {
        archiveIngest(skeets: skeets)
        touchCache("list", key: listID)
        let current = listSkeets[listID] ?? []
        let merged = mergePreservingExisting(current, skeets)
        listSkeets[listID] = merged.skeets
        objectWillChange.send()
        return merged.added
    }

    @discardableResult
    func appendListSkeets(listID: String, skeets: [Skeet]) -> Int {
        archiveIngest(skeets: skeets)
        touchCache("list", key: listID)
        let current = listSkeets[listID] ?? []
        let merged = appendUnique(current, skeets)
        listSkeets[listID] = merged.skeets
        objectWillChange.send()
        return merged.added
    }

    @discardableResult
    func appendSearchSkeets(_ skeets: [Skeet]) -> Int {
        archiveIngest(skeets: skeets)
        let merged = appendUnique(searchSkeets, skeets)
        searchSkeets = merged.skeets
        objectWillChange.send()
        return merged.added
    }

    @discardableResult
    func appendSearchAccounts(_ accounts: [Account]) -> Int {
        archiveIngest(accounts: accounts)
        var seen = Set(searchAccounts.map(\.id))
        var result = searchAccounts
        var added = 0
        for account in accounts where seen.insert(account.id).inserted {
            result.append(account)
            added += 1
        }
        searchAccounts = result
        objectWillChange.send()
        return added
    }

    func setReplies(skeetID: String, replies: [Skeet]) {
        // Touch before archiveIngest trims other caches so this thread cannot
        // be evicted by its own incoming page.
        touchCache("replies", key: skeetID)
        archiveIngest(skeets: replies)
        skeetReplies[skeetID] = deduplicated(replies)
        objectWillChange.send()
    }

    /// Keeps a skeet from the detail endpoint so quoted skeets and other IDs
    /// can show live content. A blocked placeholder is indexed only, since it
    /// must not replace a saved copy in the archive.
    func setDetailSkeet(_ skeet: Skeet, archive: Bool = true) {
        if archive {
            archiveIngest(skeets: [skeet])
        }
        touchCache("detail", key: skeet.id)
        indexSkeet(skeet)
        detailSkeets[skeet.id] = skeet
        objectWillChange.send()
    }

    @discardableResult
    func appendReplies(skeetID: String, replies: [Skeet]) -> Int {
        touchCache("replies", key: skeetID)
        let current = skeetReplies[skeetID] ?? []
        let deletedIDs = Set(
            current.filter { $0.deletedAt != nil }.map { SkeetID.uri($0.id) }
        )
        let incomingIDs = Set(replies.map { SkeetID.uri($0.id) })
        let reappeared = deletedIDs.intersection(incomingIDs)
        archiveIngest(skeets: replies)
        for id in reappeared {
            SkeetArchiveStore.shared.clearDeleted(skeetID: id)
        }
        let merged = appendUnique(current, replies)
        var rows = merged.skeets
        // A reply that reappears on a later page clears its local tombstone.
        if !reappeared.isEmpty {
            for index in rows.indices where reappeared.contains(SkeetID.uri(rows[index].id)) {
                rows[index].deletedAt = nil
                rows[index].deletedReason = nil
            }
        }
        skeetReplies[skeetID] = rows
        if merged.added > 0 || !reappeared.isEmpty {
            objectWillChange.send()
        }
        return merged.added
    }

    /// Adds a reply posted from this app to its parent's thread and bumps the
    /// parent's reply count, so the detail view shows it before Bluesky has
    /// indexed it.
    func addLocalReply(_ reply: Skeet, to parentID: String) {
        let parent = SkeetID.uri(parentID)
        guard !parent.isEmpty else { return }
        let added = appendReplies(skeetID: parent, replies: [reply])
        guard added > 0 else { return }
        mutateSkeet(id: parent) { skeet in
            skeet.replyCount += 1
        }
    }

    /// A background detail refresh should update the first page without
    /// throwing away pages the user already loaded. An empty refresh is also
    /// not proof that every reply disappeared, so keep the existing rows.
    func mergeReplies(skeetID: String, replies: [Skeet]) {
        touchCache("replies", key: skeetID)
        let current = skeetReplies[skeetID] ?? []
        let deletedIDs = Set(
            current.filter { $0.deletedAt != nil }.map { SkeetID.uri($0.id) }
        )
        let incomingIDs = Set(replies.map { SkeetID.uri($0.id) })
        let reappeared = deletedIDs.intersection(incomingIDs)
        archiveIngest(skeets: replies)
        for id in reappeared {
            SkeetArchiveStore.shared.clearDeleted(skeetID: id)
        }
        let merged = mergePreservingExisting(current, replies)
        var rows = merged.skeets
        // A reply that is back in the thread clears its local tombstone.
        if !reappeared.isEmpty {
            for index in rows.indices where reappeared.contains(SkeetID.uri(rows[index].id)) {
                rows[index].deletedAt = nil
                rows[index].deletedReason = nil
            }
        }
        skeetReplies[skeetID] = rows
        objectWillChange.send()
    }

    /// Applies fresh action state to every cached reply, including replies on
    /// pages that were not part of the reloaded first page.
    func updateReplyActionStates(
        skeetID: String,
        states: [String: ReplyActionState]
    ) {
        guard !states.isEmpty else { return }
        let root = SkeetID.uri(skeetID)
        let keys = skeetReplies.keys.filter { SkeetID.uri($0) == root }
        var changed = false
        for key in keys {
            guard var rows = skeetReplies[key] else { continue }
            for index in rows.indices {
                guard let state = states[SkeetID.uri(rows[index].id)] else {
                    continue
                }
                rows[index].replyCount = state.replyCount
                rows[index].replyDisabled = state.replyDisabled
                rows[index].reskeetCount = state.reskeetCount
                rows[index].likeCount = state.likeCount
                rows[index].bookmarkCount = state.bookmarkCount
                rows[index].isLiked = state.isLiked
                rows[index].isReskeeted = state.isReskeeted
                rows[index].isBookmarked = state.isBookmarked
                changed = true
            }
            skeetReplies[key] = rows
        }
        if changed {
            objectWillChange.send()
        }
    }

    /// Marks replies that are gone from the server but still have a saved
    /// copy locally. The rows stay visible with the same "Deleted" badge the
    /// timeline uses.
    /// - Returns: The IDs actually marked. Replies from the last few minutes
    ///   are skipped: a reply just posted from this app can be missing from
    ///   the thread until Bluesky indexes it.
    @discardableResult
    func markRepliesDeleted(
        skeetID: String,
        missingIDs: Set<String>,
        reason: String = "Deleted from Bluesky"
    ) -> Set<String> {
        guard !missingIDs.isEmpty else { return [] }
        let root = SkeetID.uri(skeetID)
        let keys = skeetReplies.keys.filter { SkeetID.uri($0) == root }
        let now = Date()
        var marked: Set<String> = []
        for key in keys {
            guard var rows = skeetReplies[key] else { continue }
            for index in rows.indices {
                let id = SkeetID.uri(rows[index].id)
                guard missingIDs.contains(id),
                      rows[index].deletedAt == nil,
                      now.timeIntervalSince(rows[index].date) > 300 else {
                    continue
                }
                rows[index].deletedAt = now
                rows[index].deletedReason = reason
                marked.insert(id)
            }
            skeetReplies[key] = rows
        }
        if !marked.isEmpty {
            objectWillChange.send()
        }
        return marked
    }

    /// Moves a cached reply thread when a detail request resolves an alias
    /// (`uri|cid` or a placeholder) to the canonical AT URI.
    func moveReplyThread(from oldID: String, to newID: String) {
        guard oldID != newID,
              let replies = skeetReplies.removeValue(forKey: oldID) else {
            return
        }
        objectWillChange.send()
        touchCache("replies", key: newID)
        let current = skeetReplies[newID] ?? []
        skeetReplies[newID] = deduplicated(current + replies)
    }

    private func deduplicated(_ skeets: [Skeet]) -> [Skeet] {
        var seen = Set<String>()
        return skeets.filter { seen.insert($0.id).inserted }
    }

    private func prependUnique(
        _ existing: [Skeet],
        _ incoming: [Skeet]
    ) -> (skeets: [Skeet], added: Int) {
        var seen = Set<String>()
        var result: [Skeet] = []
        for skeet in incoming + existing where seen.insert(skeet.id).inserted {
            result.append(skeet)
        }
        return (result, max(0, result.count - existing.count))
    }

    private func appendUnique(
        _ existing: [Skeet],
        _ incoming: [Skeet]
    ) -> (skeets: [Skeet], added: Int) {
        var seen = Set(existing.map(\.id))
        var result = existing
        var added = 0
        for skeet in incoming where seen.insert(skeet.id).inserted {
            result.append(skeet)
            added += 1
        }
        return (result, added)
    }

    func setSearchResults(accounts: [Account], skeets: [Skeet]) {
        archiveIngest(accounts: accounts, skeets: skeets)
        searchAccounts = accounts
        searchSkeets = deduplicated(skeets)
        for account in accounts {
            profiles[account.handle.lowercased()] = account
        }
        objectWillChange.send()
    }

    /// A search refresh updates counts and adds new results without dropping
    /// loaded pages or rebuilding rows.
    func mergeSearchResults(accounts: [Account], skeets: [Skeet]) {
        archiveIngest(accounts: accounts, skeets: skeets)
        searchAccounts = accounts
        let merged = mergePreservingExisting(searchSkeets, skeets)
        searchSkeets = merged.skeets
        for account in accounts {
            profiles[account.handle.lowercased()] = account
        }
        objectWillChange.send()
    }

    func clearSearchResults() {
        searchAccounts = []
        searchSkeets = []
        objectWillChange.send()
    }

    func toggleLike(_ skeet: Skeet) {
        ensureSkeetCached(skeet)
        mutateSkeet(id: skeet.id) { skeet in
            skeet.isLiked.toggle()
            skeet.likeCount = max(0, skeet.likeCount + (skeet.isLiked ? 1 : -1))
        }
    }

    /// Applies an exact like state. Used by the optimistic action so a failed
    /// request can restore the skeet without racing another toggle.
    func setLike(skeetID: String, isLiked: Bool, likeCount: Int) {
        mutateSkeet(id: skeetID) { skeet in
            skeet.isLiked = isLiked
            skeet.likeCount = max(0, likeCount)
        }
    }

    func toggleReskeet(_ skeet: Skeet) {
        ensureSkeetCached(skeet)
        mutateSkeet(id: skeet.id) { skeet in
            skeet.isReskeeted.toggle()
            skeet.reskeetCount = max(0, skeet.reskeetCount + (skeet.isReskeeted ? 1 : -1))
        }
    }

    /// Applies an exact reskeet state so a failed request can restore the
    /// skeet without racing another toggle.
    func setReskeet(skeetID: String, isReskeeted: Bool, reskeetCount: Int) {
        mutateSkeet(id: skeetID) { skeet in
            skeet.isReskeeted = isReskeeted
            skeet.reskeetCount = max(0, reskeetCount)
        }
    }

    /// Ensures a skeet exists in mutable caches so optimistic toggles work
    /// for detail/placeholder rows that aren't in feed arrays.
    private func ensureSkeetCached(_ skeet: Skeet) {
        let canonical = SkeetID.uri(skeet.id)
        if skeetsByID[skeet.id] != nil || skeetsByID[canonical] != nil
            || detailSkeets[skeet.id] != nil || detailSkeets[canonical] != nil {
            return
        }
        // Present in a feed array? mutateSkeet will find it.
        if homeSkeets.contains(where: { SkeetID.uri($0.id) == canonical })
            || followingSkeets.contains(where: { SkeetID.uri($0.id) == canonical })
            || bookmarkedSkeets.contains(where: { SkeetID.uri($0.id) == canonical })
            || searchSkeets.contains(where: { SkeetID.uri($0.id) == canonical }) {
            return
        }
        detailSkeets[skeet.id] = skeet
        indexSkeet(skeet)
    }

    func toggleBookmark(_ skeet: Skeet) {
        ensureSkeetCached(skeet)
        mutateSkeet(id: skeet.id) { skeet in
            skeet.isBookmarked.toggle()
            skeet.bookmarkCount = max(
                0,
                skeet.bookmarkCount + (skeet.isBookmarked ? 1 : -1)
            )
        }
    }

    /// Applies an exact bookmark state so a failed request can restore the
    /// skeet without racing another toggle.
    func setBookmark(skeetID: String, isBookmarked: Bool, bookmarkCount: Int) {
        mutateSkeet(id: skeetID) { skeet in
            skeet.isBookmarked = isBookmarked
            skeet.bookmarkCount = max(0, bookmarkCount)
        }
    }

    func canDelete(_ skeet: Skeet) -> Bool {
        skeet.author.id == currentAccount.id
    }

    /// Updates an edited skeet in every cached feed. An edit gets a new
    /// status ID, so both IDs are handled. A blocked placeholder is not
    /// written back over a saved copy.
    func replaceSkeet(id oldID: String, with skeet: Skeet, archive: Bool = true) {
        let previous = skeetsByID[oldID]
        if archive {
            archiveIngest(skeets: [skeet])
        }
        replace(&homeSkeets, oldID: oldID, with: skeet)
        replace(&followingSkeets, oldID: oldID, with: skeet)
        replace(&bookmarkedSkeets, oldID: oldID, with: skeet)
        replace(&searchSkeets, oldID: oldID, with: skeet)
        for id in Array(savedSearchSkeetsByID.keys) {
            guard var updated = savedSearchSkeetsByID[id] else { continue }
            replace(&updated, oldID: oldID, with: skeet)
            savedSearchSkeetsByID[id] = updated
        }

        for handle in Array(profileSkeets.keys) {
            guard var updated = profileSkeets[handle] else { continue }
            replace(&updated, oldID: oldID, with: skeet)
            profileSkeets[handle] = updated
        }
        for key in Array(profileTabSkeets.keys) {
            guard var updated = profileTabSkeets[key] else { continue }
            replace(&updated, oldID: oldID, with: skeet)
            profileTabSkeets[key] = updated
        }
        for listID in Array(listSkeets.keys) {
            guard var updated = listSkeets[listID] else { continue }
            replace(&updated, oldID: oldID, with: skeet)
            listSkeets[listID] = updated
        }
        for skeetID in Array(skeetReplies.keys) {
            guard var updated = skeetReplies[skeetID] else { continue }
            replace(&updated, oldID: oldID, with: skeet)
            skeetReplies[skeetID] = updated
        }

        if detailSkeets.removeValue(forKey: oldID) != nil {
            detailSkeets[skeet.id] = skeet
        }

        if oldID != skeet.id,
           let replies = skeetReplies.removeValue(forKey: oldID) {
            skeetReplies[skeet.id] = replies
        }

        if let previous, previous.id != skeet.id {
            skeetsByID.removeValue(forKey: previous.id)
            if !previous.statusID.isEmpty {
                skeetsByID.removeValue(forKey: previous.statusID)
                let canonical = previous.statusID.components(separatedBy: "|").first ?? previous.statusID
                skeetsByID.removeValue(forKey: canonical)
            }
        }
        indexSkeet(skeet)
        objectWillChange.send()
    }

    func removeSkeet(id: String) {
        objectWillChange.send()
        homeSkeets.removeAll { $0.id == id }
        followingSkeets.removeAll { $0.id == id }
        bookmarkedSkeets.removeAll { $0.id == id }
        searchSkeets.removeAll { $0.id == id }
        for searchID in Array(savedSearchSkeetsByID.keys) {
            savedSearchSkeetsByID[searchID]?.removeAll { $0.id == id }
        }
        notifications.removeAll { $0.skeetID == id }
        notificationsByFilter[.all] = notifications
        for filter in NotificationFilter.allCases where filter != .all {
            notificationsByFilter[filter]?.removeAll { $0.skeetID == id }
        }

        for handle in Array(profileSkeets.keys) {
            profileSkeets[handle]?.removeAll { $0.id == id }
        }
        for key in Array(profileTabSkeets.keys) {
            profileTabSkeets[key]?.removeAll { $0.id == id }
        }
        for listID in Array(listSkeets.keys) {
            listSkeets[listID]?.removeAll { $0.id == id }
        }
        for skeetID in Array(skeetReplies.keys) {
            skeetReplies[skeetID]?.removeAll { $0.id == id }
        }
        skeetReplies.removeValue(forKey: id)
        detailSkeets.removeValue(forKey: id)
        if let removed = skeetsByID.removeValue(forKey: id), !removed.statusID.isEmpty {
            skeetsByID.removeValue(forKey: removed.statusID)
            let canonical = removed.statusID.components(separatedBy: "|").first ?? removed.statusID
            skeetsByID.removeValue(forKey: canonical)
        }
        recomputeUnreadNotificationCount()
    }

    private func replace(
        _ skeets: inout [Skeet],
        oldID: String,
        with skeet: Skeet
    ) {
        guard let index = skeets.firstIndex(where: { $0.id == oldID }) else {
            return
        }
        var replacement = skeet
        if replacement.replyContext == nil {
            replacement.replyContext = skeets[index].replyContext
        }
        // A detail fetch returns the bare skeet. Swapping it into a repost
        // row dropped the marker, and the repost moved into Skeets.
        replacement.isReskeet = skeets[index].isReskeet
        skeets.removeAll { $0.id == skeet.id }
        let insertionIndex = min(index, skeets.count)
        skeets.insert(replacement, at: insertionIndex)
    }

    /// Applies an interaction change to every cached copy. Only the changed
    /// skeet is re-indexed, not the whole ID index.
    private func mutateSkeet(id: String, _ transform: (inout Skeet) -> Void) {
        // Every cache that holds a copy must change. Home and Following hold
        // the same posts, so stopping at the first hit left stale copies.
        let home = mutate(&homeSkeets, id: id, transform)
        let following = mutate(&followingSkeets, id: id, transform)
        let bookmarked = mutate(&bookmarkedSkeets, id: id, transform)
        let search = mutate(&searchSkeets, id: id, transform)
        var updated = home ?? following ?? bookmarked ?? search

        for searchID in Array(savedSearchSkeetsByID.keys) {
            guard var skeets = savedSearchSkeetsByID[searchID] else { continue }
            if let result = mutate(&skeets, id: id, transform) {
                savedSearchSkeetsByID[searchID] = skeets
                if updated == nil { updated = result }
            }
        }

        for handle in Array(profileSkeets.keys) {
            guard var skeets = profileSkeets[handle] else { continue }
            if let result = mutate(&skeets, id: id, transform) {
                profileSkeets[handle] = skeets
                if updated == nil { updated = result }
            }
        }
        for key in Array(profileTabSkeets.keys) {
            guard var skeets = profileTabSkeets[key] else { continue }
            if let result = mutate(&skeets, id: id, transform) {
                profileTabSkeets[key] = skeets
                if updated == nil { updated = result }
            }
        }
        for listID in Array(listSkeets.keys) {
            guard var skeets = listSkeets[listID] else { continue }
            if let result = mutate(&skeets, id: id, transform) {
                listSkeets[listID] = skeets
                if updated == nil { updated = result }
            }
        }
        for skeetID in Array(skeetReplies.keys) {
            guard var skeets = skeetReplies[skeetID] else { continue }
            if let result = mutate(&skeets, id: id, transform) {
                skeetReplies[skeetID] = skeets
                if updated == nil { updated = result }
            }
        }
        let canonical = SkeetID.uri(id)
        let detailKey = detailSkeets[id] != nil ? id : (detailSkeets[canonical] != nil ? canonical : nil)
        if let detailKey, var detail = detailSkeets[detailKey] {
            transform(&detail)
            detailSkeets[detailKey] = detail
            if detail.id != detailKey { detailSkeets[detail.id] = detail }
            if updated == nil { updated = detail }
        }
        if let notified = mutateNotificationSkeets(id: id, transform), updated == nil {
            updated = notified
        }

        if let updated {
            indexSkeet(updated)
            // Likes, reskeets and bookmarks from this app are recorded for
            // the account straight away, not at the next server copy.
            SkeetArchiveStore.shared.recordViewerState(
                viewerID: currentAccount.id,
                skeetID: updated.id.hasPrefix("at://") ? updated.id : updated.statusID,
                isLiked: updated.isLiked,
                isReskeeted: updated.isReskeeted,
                isBookmarked: updated.isBookmarked
            )
        } else {
            // No cache held the skeet, so rebuild the full index to avoid a
            // stale entry.
            rebuildSkeetIndex()
        }
        objectWillChange.send()
    }

    /// Notification rows keep their own copy of the subject skeet. Likes and
    /// reskeets from the notification row or anywhere else must reach it, or
    /// the row and the detail view show different state.
    @discardableResult
    private func mutateNotificationSkeets(
        id: String,
        _ transform: (inout Skeet) -> Void
    ) -> Skeet? {
        let canonical = SkeetID.uri(id)
        func matchingIndices(_ items: [NotificationItem]) -> [Int] {
            items.indices.filter { index in
                guard let skeet = items[index].skeet else { return false }
                return SkeetID.uri(skeet.id) == canonical
            }
        }

        var updated: Skeet?
        let allIndices = matchingIndices(notifications)
        if !allIndices.isEmpty {
            var items = notifications
            for index in allIndices {
                transform(&items[index].skeet!)
                updated = items[index].skeet
            }
            notifications = items
        }
        for filter in Array(notificationsByFilter.keys) {
            guard var items = notificationsByFilter[filter] else { continue }
            let indices = matchingIndices(items)
            guard !indices.isEmpty else { continue }
            for index in indices {
                transform(&items[index].skeet!)
                if updated == nil { updated = items[index].skeet }
            }
            notificationsByFilter[filter] = items
        }
        return updated
    }

    /// Puts a freshly fetched skeet into the notification rows that show it.
    func refreshNotificationSkeets(with skeet: Skeet) {
        guard !skeet.isBlocked, skeet.author.handle != "blocked" else { return }
        if mutateNotificationSkeets(id: skeet.id, { $0 = skeet }) != nil {
            objectWillChange.send()
        }
    }

    @discardableResult
    private func mutate(
        _ skeets: inout [Skeet],
        id: String,
        _ transform: (inout Skeet) -> Void
    ) -> Skeet? {
        let canonical = SkeetID.uri(id)
        guard let index = skeets.firstIndex(where: {
            $0.id == id || $0.id == canonical || SkeetID.uri($0.id) == canonical
        }) else { return nil }
        transform(&skeets[index])
        return skeets[index]
    }

    func setAuthenticatedAccount(_ account: Account) {
        if cacheAccountID != account.id {
            // Save the previous account's latest state. Its pending debounced
            // save is tied to its ID and would be dropped after the switch.
            flushCache()
        }
        clearLiveData()
        cacheAccountID = account.id
        accounts = [account]
        currentAccountIndex = 0
        if let snapshot = TabCacheStore.shared.snapshot(for: account.id) {
            restoreCache(snapshot)
        }
        profiles[account.handle.lowercased()] = account
        objectWillChange.send()
        scheduleCachePersist()
    }

    func resetForLogout() {
        let accountID = cacheAccountID
        cachePersistTask?.cancel()
        cachePersistTask = nil
        cacheAccountID = nil
        if let accountID {
            TabCacheStore.shared.remove(for: accountID)
            TabCacheStore.shared.flush()
        }
        ScrollPositionStore.clearAll()
        accounts = []
        currentAccountIndex = 0
        clearLiveData()
        objectWillChange.send()
    }

    /// Ends a session without deleting the account's cached timelines, so
    /// signing back in restores them. Used when an account switch fails.
    func endSession() {
        flushCache()
        cacheAccountID = nil
        accounts = []
        currentAccountIndex = 0
        clearLiveData()
        objectWillChange.send()
    }

    private func clearLiveData() {
        homeSkeets = []
        followingSkeets = []
        bookmarkedSkeets = []
        notifications = []
        notificationsByFilter = [:]
        serverUnreadNotificationCount = nil
        serverUnreadMessageCount = nil
        unreadNotificationCount = 0
        conversations = []
        lists = []
        recentDMRecipients = []
        profiles = [:]
        profileSkeets = [:]
        profileTabSkeets = [:]
        profileFetchedAt = [:]
        loadedConversationIDs = []
        listSkeets = [:]
        skeetReplies = [:]
        detailSkeets = [:]
        skeetsByID = [:]
        cacheLastUsed = [:]
        searchAccounts = []
        searchSkeets = []
    }

    private func scheduleCachePersist() {
        guard let accountID = cacheAccountID else { return }
        cachePersistTask?.cancel()
        cachePersistTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(nanoseconds: 2_000_000_000)
            } catch {
                return
            }
            guard !Task.isCancelled,
                  let self,
                  self.cacheAccountID == accountID else {
                return
            }
            TabCacheStore.shared.save(self.makeCacheSnapshot(), for: accountID)
        }
    }

    /// Writes the newest snapshot right away. Pass `wait: true` when the
    /// process may exit right after, like on quit.
    func flushCache(wait: Bool = false) {
        cachePersistTask?.cancel()
        cachePersistTask = nil
        guard let accountID = cacheAccountID else { return }
        TabCacheStore.shared.save(makeCacheSnapshot(), for: accountID)
        TabCacheStore.shared.flush(wait: wait)
    }

    private func makeCacheSnapshot() -> TabCacheSnapshot {
        var filterCache: [String: [NotificationItem]] = [:]
        for (filter, items) in notificationsByFilter {
            filterCache[filter.rawValue] = items
        }
        return TabCacheSnapshot(
            savedAt: Date(),
            homeSkeets: Array(homeSkeets.prefix(maximumPersistedFeedSkeets)),
            followingSkeets: Array(followingSkeets.prefix(maximumPersistedFeedSkeets)),
            bookmarkedSkeets: bookmarkedSkeets,
            notifications: notifications,
            notificationsByFilter: filterCache,
            conversations: conversations,
            lists: lists,
            recentDMRecipients: recentDMRecipients,
            profiles: profiles,
            profileSkeets: profileSkeets,
            profileTabSkeets: profileTabSkeets,
            listSkeets: listSkeets,
            skeetReplies: skeetReplies,
            searchAccounts: searchAccounts,
            searchSkeets: searchSkeets,
            repliesCacheVersion: 2
        )
    }

    private func restoreCache(_ snapshot: TabCacheSnapshot) {
        homeSkeets = snapshot.homeSkeets
        followingSkeets = snapshot.followingSkeets
        bookmarkedSkeets = snapshot.bookmarkedSkeets
        notifications = cleanedNotifications(snapshot.notifications)
        notificationsByFilter = Dictionary(
            uniqueKeysWithValues: snapshot.notificationsByFilter.compactMap {
                key, items in
                NotificationFilter(rawValue: key).map {
                    ($0, cleanedNotifications(items))
                }
            }
        )
        if notifications.isEmpty, let all = notificationsByFilter[.all] {
            notifications = all
        }
        recomputeUnreadNotificationCount()
        conversations = snapshot.conversations
        loadedConversationIDs = Set(conversations.map(\.id))
        lists = snapshot.lists
        recentDMRecipients = snapshot.recentDMRecipients
        profiles = snapshot.profiles
        profileSkeets = snapshot.profileSkeets
        if (snapshot.repliesCacheVersion ?? 0) >= 2 {
            profileTabSkeets = snapshot.profileTabSkeets
        } else {
            // Skip cached reply entries that may hold the parent instead of
            // the reply. The bridge response fills them in again.
            profileTabSkeets = snapshot.profileTabSkeets.filter {
                !$0.key.hasSuffix("|replies")
            }
        }
        profileFetchedAt = Dictionary(
            uniqueKeysWithValues: (profileSkeets.keys.map { ($0, snapshot.savedAt) }
                + profileTabSkeets.keys.map { ($0, snapshot.savedAt) })
        )
        listSkeets = snapshot.listSkeets
        skeetReplies = snapshot.skeetReplies
        searchAccounts = snapshot.searchAccounts
        searchSkeets = snapshot.searchSkeets
        trimDerivedCaches()
        rebuildSkeetIndex()
    }

    /// Applies the fast profile header: banner, counts, bio, and follow
    /// flags. Does not mark the profile feed as loaded.
    func applyProfileHeader(_ remote: Account) {
        let key = remote.handle.lowercased()
        guard !key.isEmpty else { return }

        var merged = remote
        if let existing = profiles[key] {
            let name = remote.name.isEmpty ? existing.name : remote.name
            merged = Account(
                id: remote.id,
                name: name,
                handle: remote.handle,
                initials: name == remote.name ? remote.initials : existing.initials,
                avatarHex: name == remote.name ? remote.avatarHex : existing.avatarHex,
                isVerified: remote.isVerified || existing.isVerified,
                bio: remote.bio.isEmpty ? existing.bio : remote.bio,
                following: remote.following == 0 ? existing.following : remote.following,
                followers: remote.followers == 0 ? existing.followers : remote.followers,
                isFollowing: remote.isFollowing,
                isFollowedBy: remote.isFollowedBy ?? existing.isFollowedBy,
                avatarURL: remote.avatarURL ?? existing.avatarURL,
                bannerURL: remote.bannerURL ?? existing.bannerURL,
                website: remote.website ?? existing.website,
                pronouns: remote.pronouns,
                profileLinks: remote.profileLinks
            )
        }
        profiles[key] = merged

        if let index = accounts.firstIndex(where: {
            (!remote.id.isEmpty && $0.id == remote.id) || $0.handle.lowercased() == key
        }) {
            accounts[index] = merged
        }
        objectWillChange.send()
    }

    /// Applies follow flags from the fast profile header. Counts and fields
    /// like bio and website stay untouched.
    func applyRemoteFollowState(
        accountID: String,
        handle: String,
        isFollowing: Bool,
        isFollowedBy: Bool?
    ) {
        let key = handle.lowercased()
        var changed = false

        func apply(to account: inout Account) {
            guard account.isFollowing != isFollowing || account.isFollowedBy != isFollowedBy else {
                return
            }
            account.isFollowing = isFollowing
            account.isFollowedBy = isFollowedBy
            changed = true
        }

        if let index = accounts.firstIndex(where: {
            (!accountID.isEmpty && $0.id == accountID) || $0.handle.lowercased() == key
        }) {
            apply(to: &accounts[index])
        }
        if var cached = profiles[key] {
            apply(to: &cached)
            profiles[key] = cached
        }
        if changed {
            objectWillChange.send()
        }
    }

    /// Batch version of `applyRemoteFollowState` for a loaded connection list.
    /// Sends one objectWillChange for the page.
    func applyRemoteFollowStates(_ remoteAccounts: [Account]) {
        var changed = false
        for remote in remoteAccounts {
            let key = remote.handle.lowercased()
            let accountID = remote.id

            func apply(to account: inout Account) {
                guard account.isFollowing != remote.isFollowing
                        || account.isFollowedBy != remote.isFollowedBy else { return }
                account.isFollowing = remote.isFollowing
                account.isFollowedBy = remote.isFollowedBy
                changed = true
            }

            if let index = self.accounts.firstIndex(where: {
                (!accountID.isEmpty && $0.id == accountID) || $0.handle.lowercased() == key
            }) {
                var account = self.accounts[index]
                apply(to: &account)
                self.accounts[index] = account
            }
            if var cached = profiles[key] {
                apply(to: &cached)
                profiles[key] = cached
            }
        }
        if changed {
            objectWillChange.send()
        }
    }

    func setFollowing(account: Account, isFollowing: Bool) {
        let wasFollowing = (profileAccount(for: account.handle) ?? account).isFollowing
        let delta = wasFollowing == isFollowing ? 0 : (isFollowing ? 1 : -1)
        var changed = false

        if let index = accounts.firstIndex(where: { $0.id == account.id }),
           accounts[index].isFollowing != isFollowing {
            accounts[index].isFollowing = isFollowing
            if delta != 0 {
                accounts[index].followers = max(0, accounts[index].followers + delta)
            }
            changed = true
        }

        let key = account.handle.lowercased()
        if var cached = profiles[key] {
            if cached.isFollowing != isFollowing {
                cached.isFollowing = isFollowing
                if delta != 0 {
                    cached.followers = max(0, cached.followers + delta)
                }
                profiles[key] = cached
                changed = true
            }
        } else {
            var cached = account
            if cached.isFollowing != isFollowing {
                cached.isFollowing = isFollowing
                if delta != 0 {
                    cached.followers = max(0, cached.followers + delta)
                }
                profiles[key] = cached
                changed = true
            }
        }

        if changed {
            objectWillChange.send()
        }
    }

    private func storedNotifications(
        for filter: NotificationFilter
    ) -> [NotificationItem] {
        filter == .all ? notifications : (notificationsByFilter[filter] ?? [])
    }

    /// Skips duplicate IDs from cached notifications. Types come from the
    /// Bluesky bridge, so text guessing is not needed.
    private func cleanedNotifications(
        _ items: [NotificationItem]
    ) -> [NotificationItem] {
        var seen = Set<String>()
        return items.compactMap { item in
            guard seen.insert(item.id).inserted else { return nil }
            return item
        }
    }

    private struct ActionGroupSignature {
        let type: NotificationType
        let actorKey: String
        let day: Date
        let subjectIDs: Set<String>
    }

    private func notificationActorKey(_ item: NotificationItem) -> String {
        let value = item.actor.id.isEmpty ? item.actor.handle : item.actor.id
        return value.lowercased()
    }

    private func notificationDay(_ date: Date) -> Date {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0) ?? .gmt
        return calendar.startOfDay(for: date)
    }

    private func notificationSubjectID(_ item: NotificationItem) -> String {
        if item.type == .reply, let parentID = item.replyContext?.statusID, !parentID.isEmpty {
            return parentID
        }
        for value in [item.skeet?.statusID, item.skeet?.id, item.skeetID] {
            guard let value, !value.isEmpty else { continue }
            return value
        }
        return ""
    }

    private func actionGroupSignatures(
        from items: [NotificationItem]
    ) -> [ActionGroupSignature] {
        items.compactMap { item in
            guard item.isActionGroup else { return nil }
            var subjects = Set<String>()
            for skeet in item.groupedSkeets {
                if !skeet.statusID.isEmpty {
                    subjects.insert(skeet.statusID)
                } else if !skeet.id.isEmpty {
                    subjects.insert(skeet.id)
                }
            }
            if let parentID = item.replyContext?.statusID, !parentID.isEmpty {
                subjects.insert(parentID)
            }
            if let skeetID = item.skeetID, !skeetID.isEmpty {
                subjects.insert(skeetID)
            }
            let actorKey = notificationActorKey(item)
            guard !actorKey.isEmpty, !subjects.isEmpty else { return nil }
            return ActionGroupSignature(
                type: item.type,
                actorKey: actorKey,
                day: notificationDay(item.date),
                subjectIDs: subjects
            )
        }
    }

    private func isSuperseded(
        _ item: NotificationItem,
        by groups: [ActionGroupSignature]
    ) -> Bool {
        let actorKey = notificationActorKey(item)
        let day = notificationDay(item.date)
        let subject = notificationSubjectID(item)
        guard !actorKey.isEmpty, !subject.isEmpty else { return false }
        return groups.contains { group in
            group.type == item.type
                && group.actorKey == actorKey
                && group.day == day
                && group.subjectIDs.contains(subject)
        }
    }

    func notifications(for filter: NotificationFilter) -> [NotificationItem] {
        let items = cleanedNotifications(storedNotifications(for: filter))
        let mutes = MuteFilterStore.shared
        guard mutes.hasActiveFilters else { return items }
        return items.filter { !mutes.isMuted($0) }
    }

    @discardableResult
    func mergeNotifications(
        _ items: [NotificationItem],
        filter: NotificationFilter = .all
    ) -> Int {
        archiveNotificationSkeets(items)
        let stored = cleanedNotifications(storedNotifications(for: filter))
        let refreshed = applyReadState(to: items)
        let incomingIDs = Set(refreshed.map(\.id))
        let incomingSourceIDs = Set(refreshed.flatMap(\.sourceIDs))
        let groups = actionGroupSignatures(from: refreshed)
        // A grouped refresh wins over ungrouped rows with the same Bluesky IDs.
        // It also refreshes cache rows for the same actor, action, day, and posts.
        let existing = stored.filter { item in
            if incomingIDs.contains(item.id) { return true }
            if incomingSourceIDs.contains(item.id) { return false }
            return !isSuperseded(item, by: groups)
        }
        let existingIDs = Set(existing.map(\.id))
        let incomingByID = Dictionary(
            refreshed.map { ($0.id, $0) },
            uniquingKeysWith: { _, new in new }
        )
        var seenNew = Set<String>()
        var newItems: [NotificationItem] = []
        for item in refreshed
            where !existingIDs.contains(item.id)
                && seenNew.insert(item.id).inserted {
            newItems.append(item)
        }
        // Cached notifications may not have the subject skeet. Backfill it
        // from the refresh without changing row identity or read state.
        let updatedExisting = existing.map { item -> NotificationItem in
            guard let incoming = incomingByID[item.id] else { return item }
            return backfillNotification(item, from: incoming)
        }
        // Refresh updates rows in place and adds unseen notifications.
        let merged = newItems + updatedExisting
        notificationsByFilter[filter] = merged
        if filter == .all {
            notifications = merged
            recomputeUnreadNotificationCount()
        }
        objectWillChange.send()
        return newItems.count
    }

    @discardableResult
    func appendNotifications(
        _ items: [NotificationItem],
        filter: NotificationFilter = .all
    ) -> Int {
        archiveNotificationSkeets(items)
        let incoming = applyReadState(to: items)
        let incomingIDs = Set(incoming.map(\.id))
        let incomingSourceIDs = Set(incoming.flatMap(\.sourceIDs))
        let groups = actionGroupSignatures(from: incoming)
        var current = cleanedNotifications(storedNotifications(for: filter)).filter { item in
            if incomingIDs.contains(item.id) { return true }
            if incomingSourceIDs.contains(item.id) { return false }
            return !isSuperseded(item, by: groups)
        }
        var seen = Set(current.map(\.id))
        var added = 0
        let incomingByID = Dictionary(
            incoming.map { ($0.id, $0) },
            uniquingKeysWith: { _, new in new }
        )
        for item in incoming where seen.insert(item.id).inserted {
            current.append(item)
            added += 1
        }
        var backfilled = false
        for index in current.indices {
            guard let item = incomingByID[current[index].id] else { continue }
            let updated = backfillNotification(current[index], from: item)
            if updated != current[index] {
                current[index] = updated
                backfilled = true
            }
        }
        if added > 0 || backfilled {
            notificationsByFilter[filter] = current
            if filter == .all {
                notifications = current
                recomputeUnreadNotificationCount()
            }
            objectWillChange.send()
        }
        return added
    }

    /// Notification rows carry full skeets from Bluesky (the replies,
    /// mentions and quotes, and your own liked or reskeeted posts). Record them
    /// like any other loaded skeet. Archive only: they are not feed rows, so
    /// they stay out of the store's caches.
    private func archiveNotificationSkeets(_ items: [NotificationItem]) {
        var seen = Set<String>()
        var skeets: [Skeet] = []
        for item in items {
            for skeet in [item.skeet].compactMap({ $0 }) + item.groupedSkeets
            where skeet.id.hasPrefix("at://") && seen.insert(skeet.id).inserted {
                skeets.append(skeet)
            }
        }
        if !skeets.isEmpty {
            SkeetArchiveStore.shared.upsert(skeets: skeets, viewerID: currentAccount.id)
        }
    }

    private func backfillNotification(
        _ item: NotificationItem,
        from incoming: NotificationItem
    ) -> NotificationItem {
        var copy = item
        // The refresh is authoritative for the subject skeet. Keeping the
        // cached copy froze its counts at whatever they were when the
        // notification first arrived, usually 0 for a new reply or mention.
        // Cached reply rows may also hold the parent post as `skeet`.
        if let incomingSkeet = incoming.skeet {
            copy.skeet = incomingSkeet
        }
        if !(incoming.replyText ?? "").isEmpty,
           copy.type == .reply || (copy.replyText ?? "").isEmpty {
            copy.replyText = incoming.replyText
        }
        if incoming.replyContext != nil {
            copy.replyContext = incoming.replyContext
        }
        if !incoming.groupedSkeets.isEmpty,
           incoming.groupedSkeets.count >= copy.groupedSkeets.count {
            copy.groupedSkeets = incoming.groupedSkeets
        }
        if copy.type != incoming.type {
            copy.type = incoming.type
        }
        if copy.text != incoming.text {
            copy.text = incoming.text
        }
        if incoming.actors.count > copy.actors.count {
            copy.actors = incoming.actors
        }
        if incoming.sourceIDs.count > copy.sourceIDs.count {
            copy.sourceIDs = incoming.sourceIDs
        }
        return copy
    }

    private func applyReadState(to items: [NotificationItem]) -> [NotificationItem] {
        items.map { item in
            var copy = item
            copy.isRead = item.isRead
                || readNotificationIDs.contains(item.id)
                || item.sourceIDs.contains { readNotificationIDs.contains($0) }
            return copy
        }
    }

    func markAllNotificationsRead() {
        let allNotifications = notifications(for: .all)
        guard allNotifications.contains(where: { !$0.isRead }) else { return }
        objectWillChange.send()
        for index in notifications.indices {
            notifications[index].isRead = true
            readNotificationIDs.insert(notifications[index].id)
        }
        notificationsByFilter[.all] = notifications
        for filter in NotificationFilter.allCases where filter != .all {
            guard var items = notificationsByFilter[filter] else { continue }
            for index in items.indices {
                items[index].isRead = true
                readNotificationIDs.insert(items[index].id)
            }
            notificationsByFilter[filter] = items
        }
        serverUnreadNotificationCount = 0
        unreadNotificationCount = 0
        UserDefaults.standard.set(
            Array(readNotificationIDs),
            forKey: readNotificationKey
        )
    }

    func conversation(with id: String) -> Conversation? {
        conversations.first { $0.id == id }
    }

    /// Keeps a locally opened DM conversation alive until its history loads.
    func ensureConversation(_ conversation: Conversation) {
        if conversations.contains(where: { $0.id == conversation.id }) { return }
        if conversations.contains(where: { $0.participant.id == conversation.participant.id }) {
            return
        }
        objectWillChange.send()
        conversations.append(conversation)
    }

    func markConversationRead(id: String) {
        guard let index = conversations.firstIndex(where: { $0.id == id }),
              conversations[index].unreadCount != 0 else {
            return
        }
        objectWillChange.send()
        conversations[index].unreadCount = 0
        if let serverUnreadMessageCount {
            self.serverUnreadMessageCount = max(0, serverUnreadMessageCount - 1)
        }
    }

    func markAllConversationsRead() {
        guard conversations.contains(where: { $0.unreadCount > 0 }) else { return }
        objectWillChange.send()
        for index in conversations.indices {
            conversations[index].unreadCount = 0
        }
        serverUnreadMessageCount = 0
    }

    func setConversations(_ newConversations: [Conversation]) {
        var existing = Dictionary(
            uniqueKeysWithValues: conversations.map { ($0.participant.id, $0) }
        )
        for conversation in newConversations {
            guard let previous = existing[conversation.participant.id] else {
                existing[conversation.participant.id] = conversation
                continue
            }

            var merged = conversation
            let hasLoadedHistory = loadedConversationIDs.contains(previous.id)
                || loadedConversationIDs.contains(conversation.id)
            if hasLoadedHistory || (conversation.messages.isEmpty
                                    && !previous.messages.isEmpty) {
                // The inbox only has the newest message. Keep loaded history
                // so a background refresh does not shrink the chat to one bubble.
                merged.messages = mergeMessages(
                    newer: conversation.messages,
                    older: previous.messages
                )
                if hasLoadedHistory {
                    loadedConversationIDs.insert(conversation.id)
                }
            }
            existing[conversation.participant.id] = merged
        }

        conversations = newConversations.map { conversation in
            existing[conversation.participant.id] ?? conversation
        }
        loadedConversationIDs.formIntersection(Set(conversations.map(\.id)))
        objectWillChange.send()
    }

    private func mergeMessages(newer: [Message], older: [Message]) -> [Message] {
        var seen = Set<String>()
        var merged: [Message] = []
        for message in newer + older where seen.insert(message.id).inserted {
            merged.append(message)
        }
        return merged.sorted { $0.date < $1.date }
    }

    func setMessages(conversationID: String, messages: [Message]) {
        guard let index = conversations.firstIndex(where: { $0.id == conversationID }) else {
            return
        }
        objectWillChange.send()
        conversations[index].messages = messages.sorted { $0.date < $1.date }
        loadedConversationIDs.insert(conversationID)
    }

    @discardableResult
    func prependMessages(conversationID: String, messages: [Message]) -> Int {
        guard let index = conversations.firstIndex(where: { $0.id == conversationID }) else {
            return 0
        }
        let existingIDs = Set(conversations[index].messages.map(\.id))
        let older = messages.filter { !existingIDs.contains($0.id) }
        guard !older.isEmpty else { return 0 }
        objectWillChange.send()
        conversations[index].messages = (older + conversations[index].messages)
            .sorted { $0.date < $1.date }
        loadedConversationIDs.insert(conversationID)
        return older.count
    }

    func removeMessage(conversationID: String, messageID: String) {
        guard let index = conversations.firstIndex(where: { $0.id == conversationID }) else {
            return
        }
        objectWillChange.send()
        conversations[index].messages.removeAll { $0.id == messageID }
    }

    func addMessageReaction(
        conversationID: String,
        messageID: String,
        emoji: String
    ) {
        mutateMessage(conversationID: conversationID, messageID: messageID) { message in
            guard !message.reactions.contains(where: {
                $0.emoji == emoji && $0.isMine
            }) else { return }
            message.reactions.append(
                MessageReaction(emoji: emoji, senderID: currentAccount.id, isMine: true)
            )
        }
    }

    func removeMessageReaction(
        conversationID: String,
        messageID: String,
        emoji: String
    ) {
        mutateMessage(conversationID: conversationID, messageID: messageID) { message in
            message.reactions.removeAll { $0.emoji == emoji && $0.isMine }
        }
    }

    private func mutateMessage(
        conversationID: String,
        messageID: String,
        _ transform: (inout Message) -> Void
    ) {
        guard let conversationIndex = conversations.firstIndex(where: {
            $0.id == conversationID
        }),
        let messageIndex = conversations[conversationIndex].messages.firstIndex(where: {
            $0.id == messageID
        }) else {
            return
        }
        objectWillChange.send()
        transform(&conversations[conversationIndex].messages[messageIndex])
    }

    func setRecentDMRecipients(_ recipients: [Account]) {
        var seen = Set<String>()
        recentDMRecipients = recipients.filter { seen.insert($0.id).inserted }
        objectWillChange.send()
    }

    func recordSentDM(account: Account, message: Message) {
        if let index = conversations.firstIndex(where: { $0.participant.id == account.id }) {
            objectWillChange.send()
            conversations[index].messages.append(message)
            conversations[index].unreadCount = 0
            let updated = conversations.remove(at: index)
            conversations.insert(updated, at: 0)
        } else {
            let conversation = Conversation(
                id: "\(account.id)-\(currentAccount.id)",
                participant: account,
                messages: [message],
                unreadCount: 0
            )
            objectWillChange.send()
            conversations.insert(conversation, at: 0)
        }

        recentDMRecipients.removeAll { $0.id == account.id }
        recentDMRecipients.insert(account, at: 0)
        if recentDMRecipients.count > 20 {
            recentDMRecipients = Array(recentDMRecipients.prefix(20))
        }
        profiles[account.handle.lowercased()] = account
    }

    func markConversationRead(_ conversationID: String) {
        guard let index = conversations.firstIndex(where: { $0.id == conversationID }) else {
            return
        }
        guard conversations[index].unreadCount != 0 else { return }
        objectWillChange.send()
        conversations[index].unreadCount = 0
    }
}
