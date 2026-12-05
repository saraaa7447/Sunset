import Foundation

/// A snapshot of live data already loaded in the app. It is saved to Application
/// Support so a fresh launch can show the same tabs before the bridge refreshes them.
struct TabCacheSnapshot: Codable {
    var savedAt: Date
    var homeSkeets: [Skeet] = []
    var followingSkeets: [Skeet] = []
    var bookmarkedSkeets: [Skeet] = []
    var notifications: [NotificationItem] = []
    var notificationsByFilter: [String: [NotificationItem]] = [:]
    var lists: [SunsetList] = []
    var profiles: [String: Account] = [:]
    var profileSkeets: [String: [Skeet]] = [:]
    var profileTabSkeets: [String: [Skeet]] = [:]
    var listSkeets: [String: [Skeet]] = [:]
    var skeetReplies: [String: [Skeet]] = [:]
    var searchAccounts: [Account] = []
    var searchSkeets: [Skeet] = []
    /// Marks the cached feed shape. Cached profile replies keep their parent
    /// skeet context.
    var repliesCacheVersion: Int? = nil
}

/// Stores the per-account tab cache. Snapshots are grouped by account ID so one
/// account never inherits another's timeline.
@MainActor
final class TabCacheStore {
    static let shared = TabCacheStore()

    private var snapshots: [String: TabCacheSnapshot] = [:]
    private let fileURL: URL
    private let writeQueue = DispatchQueue(
        label: "Sunset.tab-cache",
        qos: .utility
    )
    private var persistTask: Task<Void, Never>?

    private init() {
        let support = FileManager.default.urls(
            for: .applicationSupportDirectory,
            in: .userDomainMask
        ).first ?? FileManager.default.homeDirectoryForCurrentUser
        fileURL = support
            .appendingPathComponent("Sunset", isDirectory: true)
            .appendingPathComponent("tab_cache.json")
        load()
    }

    func snapshot(for accountID: String) -> TabCacheSnapshot? {
        snapshots[accountID]
    }

    func save(_ snapshot: TabCacheSnapshot, for accountID: String) {
        guard !accountID.isEmpty else { return }
        snapshots[accountID] = snapshot
        schedulePersist()
    }

    func remove(for accountID: String) {
        snapshots.removeValue(forKey: accountID)
        schedulePersist()
    }

    /// Called at quit, logout, and account switches so pending debounced writes
    /// aren't lost. Wait only when the process may exit right after.
    func flush(wait: Bool = false) {
        persistTask?.cancel()
        persistTask = nil
        let payload = snapshots
        let url = fileURL
        if wait {
            writeQueue.sync {
                Self.write(payload, to: url)
            }
        } else {
            writeQueue.async {
                Self.write(payload, to: url)
            }
        }
    }

    private func schedulePersist() {
        persistTask?.cancel()
        persistTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(nanoseconds: 2_000_000_000)
            } catch {
                return
            }
            guard !Task.isCancelled else { return }
            self?.persistNow()
        }
    }

    private func persistNow() {
        let payload = snapshots
        let url = fileURL
        writeQueue.async {
            Self.write(payload, to: url)
        }
    }

    private nonisolated static func write(
        _ payload: [String: TabCacheSnapshot],
        to url: URL
    ) {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        guard let data = try? encoder.encode(payload) else { return }

        let directory = url.deletingLastPathComponent()
        try? FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        try? data.write(to: url, options: .atomic)
        try? FileManager.default.setAttributes(
            [.posixPermissions: 0o600],
            ofItemAtPath: url.path
        )
    }

    private func load() {
        guard let data = try? Data(contentsOf: fileURL) else { return }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        snapshots = (try? decoder.decode([String: TabCacheSnapshot].self, from: data)) ?? [:]

        // Scrub legacy cached DM fields from older tab_cache.json files immediately.
        if let raw = try? JSONSerialization.jsonObject(with: data) as? [String: [String: Any]],
           raw.values.contains(where: { $0["conversations"] != nil || $0["recentDMRecipients"] != nil }) {
            persistNow()
        }
    }
}

/// Remembers the skeet a tab was scrolled to. The read marker draws the Last
/// read line. This restores the exact viewport when the user comes back.
enum ScrollPositionStore {
    private static let defaultsKey = "Sunset.scrollPositions"

    static func lastVisible(
        accountID: String,
        scope: String = "main",
        feed: String
    ) -> String? {
        let values = UserDefaults.standard.dictionary(forKey: defaultsKey)
        return values?[
            key(accountID: accountID, feed: feed, scope: scope)
        ] as? String
    }

    static func setLastVisible(
        accountID: String,
        scope: String = "main",
        feed: String,
        itemID: String
    ) {
        guard !itemID.isEmpty, feed != "conversations" else { return }
        var values = UserDefaults.standard.dictionary(forKey: defaultsKey) ?? [:]
        values[key(accountID: accountID, feed: feed, scope: scope)] = itemID
        UserDefaults.standard.set(values, forKey: defaultsKey)
    }

    static func clearConversations() {
        guard var values = UserDefaults.standard.dictionary(forKey: defaultsKey) else { return }
        let before = values.count
        values = values.filter { !$0.key.hasSuffix("|conversations") }
        if values.count != before {
            UserDefaults.standard.set(values, forKey: defaultsKey)
        }
    }

    static func clear(
        accountID: String,
        feed: String,
        scope: String = "main"
    ) {
        var values = UserDefaults.standard.dictionary(forKey: defaultsKey) ?? [:]
        values.removeValue(
            forKey: key(accountID: accountID, feed: feed, scope: scope)
        )
        UserDefaults.standard.set(values, forKey: defaultsKey)
    }

    static func clearScope(accountID: String, scope: String) {
        guard scope != "main" else { return }
        let prefix = "\(accountID)|\(scope)|"
        var values = UserDefaults.standard.dictionary(forKey: defaultsKey) ?? [:]
        values = values.filter { !$0.key.hasPrefix(prefix) }
        UserDefaults.standard.set(values, forKey: defaultsKey)
    }

    static func clearAll() {
        UserDefaults.standard.removeObject(forKey: defaultsKey)
    }

    private static func key(
        accountID: String,
        feed: String,
        scope: String
    ) -> String {
        scope == "main"
            ? "\(accountID)|\(feed)"
            : "\(accountID)|\(scope)|\(feed)"
    }
}

/// Persists the main tab and sub-feed the user had open. Detail screens aren't
/// restored because their content depends on live data.
enum NavigationStateStore {
    private static let panelKey = "Sunset.selectedPanel"
    private static let homeFeedKey = "Sunset.homeFeed"
    private static let homeTimelineTabKey = "Sunset.homeTimelineTab"
    private static let profileTabKey = "Sunset.selectedProfileTab"
    private static let notificationFilterKey = "Sunset.notificationFilter"
    private static let exploreQueryKey = "Sunset.exploreQuery"

    static var panel: Panel? {
        guard UserDefaults.standard.object(forKey: panelKey) != nil else {
            return nil
        }
        return Panel(rawValue: UserDefaults.standard.integer(forKey: panelKey))
    }

    static func save(panel: Panel) {
        UserDefaults.standard.set(panel.rawValue, forKey: panelKey)
    }

    static var homeFeed: HomeFeed? {
        homeTimelineTab.defaultFeed
    }

    static var homeTimelineTab: HomeTimelineTab {
        if let raw = UserDefaults.standard.string(forKey: homeTimelineTabKey) {
            if raw == "following" { return .following }
            if raw == "forYou" { return .forYou }
            if raw.hasPrefix("savedSearch:") {
                let idString = String(raw.dropFirst("savedSearch:".count))
                if let id = UUID(uuidString: idString) {
                    return .savedSearch(id)
                }
            }
        }
        switch UserDefaults.standard.string(forKey: homeFeedKey) {
        case "following": return .following
        default: return .forYou
        }
    }

    static func save(homeFeed: HomeFeed) {
        save(homeTimelineTab: homeFeed == .following ? .following : .forYou)
    }

    static func save(homeTimelineTab: HomeTimelineTab) {
        let value: String
        switch homeTimelineTab {
        case .forYou:
            value = "forYou"
        case .following:
            value = "following"
        case .savedSearch(let id):
            value = "savedSearch:\(id.uuidString)"
        }
        UserDefaults.standard.set(value, forKey: homeTimelineTabKey)
        // Also write the home feed string key.
        switch homeTimelineTab {
        case .following:
            UserDefaults.standard.set("following", forKey: homeFeedKey)
        default:
            UserDefaults.standard.set("forYou", forKey: homeFeedKey)
        }
    }

    static var profileTab: ProfileTab? {
        guard let raw = UserDefaults.standard.string(forKey: profileTabKey) else {
            return nil
        }
        return ProfileTab(rawValue: raw)
    }

    static func save(profileTab: ProfileTab) {
        UserDefaults.standard.set(profileTab.rawValue, forKey: profileTabKey)
    }

    static var notificationFilter: NotificationFilter? {
        guard let raw = UserDefaults.standard.string(forKey: notificationFilterKey) else {
            return nil
        }
        return NotificationFilter(rawValue: raw)
    }

    static func save(notificationFilter: NotificationFilter) {
        UserDefaults.standard.set(notificationFilter.rawValue, forKey: notificationFilterKey)
    }

    static var exploreQuery: String {
        UserDefaults.standard.string(forKey: exploreQueryKey) ?? ""
    }

    static func save(exploreQuery: String) {
        UserDefaults.standard.set(exploreQuery, forKey: exploreQueryKey)
    }
}
