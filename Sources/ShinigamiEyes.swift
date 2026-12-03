import AppKit
import Foundation
import SwiftUI

// Parts of this integration are adapted from Shinigami Eyes.
// Its MIT license is bundled at Resources/Licenses/ShinigamiEyes-MIT.txt.

enum ShinigamiEyesLabel: String, Codable, Sendable {
    case transphobic
    case tfriendly = "t-friendly"

    var color: Color {
        switch self {
        case .transphobic:
            return Color(red: 153.0 / 255.0, green: 21.0 / 255.0, blue: 21.0 / 255.0)
        case .tfriendly:
            return Color(red: 119.0 / 255.0, green: 185.0 / 255.0, blue: 30.0 / 255.0)
        }
    }
}

private struct ShinigamiEyesConfig: Decodable {
    let tfriendly: String
    let transphobic: String
    let bloomVersion: Int
    let acceptDowngrades: Bool?

    var acceptsDowngrades: Bool { acceptDowngrades ?? false }
}

private struct ShinigamiEyesBloomFilter {
    let m: Int
    let k: Int
    let buckets: [Int32]

    init(buckets: [Int32], k: Int) {
        self.k = k
        self.buckets = buckets
        self.m = buckets.count * 32
    }

    func test(_ value: String) -> Bool {
        let locations = Self.locations(for: value, m: m, k: k)
        for location in locations {
            let bucketIndex = location / 32
            let bit = Int32(truncatingIfNeeded: 1 << Int32(location % 32))
            if bucketIndex < 0 || bucketIndex >= buckets.count { return false }
            if (buckets[bucketIndex] & bit) == 0 {
                return false
            }
        }
        return true
    }

    private static func locations(for value: String, m: Int, k: Int) -> [Int] {
        var result = [Int](repeating: 0, count: k)
        guard m > 0, k > 0 else { return result }

        let a = fnv1a(value)
        let b = fnv1a(value, seed: 1_576_284_489)
        let m32 = UInt32(truncatingIfNeeded: m)
        var x = a % m32

        for i in 0..<k {
            result[i] = Int(x)
            let sum = UInt64(x) &+ UInt64(b)
            x = UInt32(truncatingIfNeeded: sum % UInt64(m32))
        }
        return result
    }

    private static func fnv1a(_ value: String, seed: UInt32 = 0) -> UInt32 {
        var hash: UInt32 = 2_166_136_261 ^ seed
        for scalar in value.unicodeScalars {
            let code = scalar.value
            let high = (code & 0xFF00) >> 8
            if high != 0 {
                hash = fnvMultiply(hash ^ UInt32(truncatingIfNeeded: high))
            }
            hash = fnvMultiply(hash ^ UInt32(truncatingIfNeeded: code & 0xFF))
        }
        return fnvMix(hash)
    }

    private static func fnvMultiply(_ value: UInt32) -> UInt32 {
        // a * 16777619 mod 2^32
        // 16777619 = 1 + (1<<1) + (1<<4) + (1<<7) + (1<<8) + (1<<24)
        var result = value &+ (value &<< 1)
        result = result &+ (value &<< 4)
        result = result &+ (value &<< 7)
        result = result &+ (value &<< 8)
        result = result &+ (value &<< 24)
        return result
    }

    private static func fnvMix(_ value: UInt32) -> UInt32 {
        var a = value
        a = a &+ (a &<< 13)
        a ^= (a >> 7)
        a = a &+ (a &<< 3)
        a ^= (a >> 17)
        a = a &+ (a &<< 5)
        return a
    }
}

private struct ShinigamiEyesCombinedFilter {
    let name: ShinigamiEyesLabel
    let parts: [ShinigamiEyesBloomFilter]

    func test(_ value: String) -> Bool {
        for (index, part) in parts.enumerated() {
            let id = index == 0 ? value : "\(value)|\(index)"
            if part.test(id) { return true }
        }
        return false
    }
}

private struct ShinigamiEyesFilterSet {
    let version: Int
    let transphobic: ShinigamiEyesCombinedFilter
    let tfriendly: ShinigamiEyesCombinedFilter

    func label(for identifier: String) -> ShinigamiEyesLabel? {
        let isTransphobic = transphobic.test(identifier)
        let isTFriendly = tfriendly.test(identifier)
        if isTransphobic == isTFriendly { return nil }
        return isTransphobic ? .transphobic : .tfriendly
    }
}

@MainActor
final class ShinigamiEyesStore: ObservableObject {
    static let shared = ShinigamiEyesStore()
    static let enabledDefaultsKey = "Sunset.shinigamiEyesEnabled"

    @Published private(set) var version: Int = 0
    @Published private(set) var overridesVersion: Int = 0
    @Published var isEnabled: Bool {
        didSet {
            UserDefaults.standard.set(isEnabled, forKey: Self.enabledDefaultsKey)
            handleEnabledChanged()
        }
    }
    private var filters: ShinigamiEyesFilterSet?
    private var cache: [String: ShinigamiEyesLabel?] = [:]
    private var loadTask: Task<Void, Never>?
    private var lastUpdateCheck: Date?

    private let configURL = URL(string: "https://raw.githubusercontent.com/shinigami-eyes/configuration/main/configuration.json")!
    private let updateInterval: TimeInterval = 4 * 60 * 60

    private init() {
        if UserDefaults.standard.object(forKey: Self.enabledDefaultsKey) == nil {
            self.isEnabled = true
        } else {
            self.isEnabled = UserDefaults.standard.bool(forKey: Self.enabledDefaultsKey)
        }
        if isEnabled {
            loadTask = Task { [weak self] in
                await self?.loadCachedAndRefreshIfNeeded()
            }
        }
    }

    private func handleEnabledChanged() {
        cache.removeAll()
        if isEnabled {
            if filters == nil {
                loadTask?.cancel()
                loadTask = Task { [weak self] in
                    await self?.loadCachedAndRefreshIfNeeded()
                }
            } else {
                loadTask?.cancel()
                loadTask = Task { [weak self] in
                    await self?.refreshIfNeeded(force: false)
                }
            }
        } else {
            loadTask?.cancel()
            loadTask = nil
            filters = nil
            version = 0
            lastUpdateCheck = nil
        }
        overridesVersion &+= 1
        objectWillChange.send()
    }

    func label(forHandle handle: String) -> ShinigamiEyesLabel? {
        let identifier = Self.identifier(forHandle: handle)
        guard !identifier.isEmpty else { return nil }
        return label(forIdentifier: identifier)
    }

    func label(forBlueskyProfileURL urlString: String) -> ShinigamiEyesLabel? {
        guard let identifier = Self.identifier(fromBlueskyProfileURL: urlString) else { return nil }
        return label(forIdentifier: identifier)
    }

    private func label(forIdentifier identifier: String) -> ShinigamiEyesLabel? {
        guard isEnabled else { return nil }
        if let override = ShinigamiEyesReporter.shared.overrideLabel(for: identifier) {
            // Optional<Optional<Label>>: .some(nil) clears, .some(.label) sets, nil leaves no override.
            return override
        }
        if let cached = cache[identifier] {
            return cached
        }
        let resolved = filters?.label(for: identifier)
        cache[identifier] = .some(resolved)
        return resolved
    }

    func mark(handle: String, as label: ShinigamiEyesLabel?) {
        guard isEnabled else { return }
        let bloom = filters?.version ?? 0
        ShinigamiEyesReporter.shared.mark(handle: handle, label: label, bloomVersion: bloom)
        invalidateOverrides()
    }

    func hasLocalOverride(forHandle handle: String) -> Bool {
        guard isEnabled else { return false }
        let identifier = Self.identifier(forHandle: handle)
        guard !identifier.isEmpty else { return false }
        return ShinigamiEyesReporter.shared.overrideLabel(for: identifier) != nil
    }

    func invalidateOverrides() {
        cache.removeAll()
        overridesVersion &+= 1
        objectWillChange.send()
    }

    /// Bluesky handles are globally unique, so the bare lowercased handle is
    /// the identifier used by the label filter and reporting state.
    nonisolated static func identifier(forHandle handle: String) -> String {
        var normalized = handle.trimmingCharacters(in: .whitespacesAndNewlines)
        if normalized.hasPrefix("@") {
            normalized.removeFirst()
        }
        return normalized.lowercased()
    }

    nonisolated static func identifier(fromBlueskyProfileURL urlString: String) -> String? {
        guard let url = URL(string: urlString),
              let host = url.host?.lowercased() else { return nil }
        let allowedHosts: Set<String> = ["bsky.app", "www.bsky.app", "staging.bsky.app"]
        guard allowedHosts.contains(host) else { return nil }

        let components = url.pathComponents.filter { !$0.isEmpty }
        guard components.count >= 2,
              components[0].lowercased() == "profile" else { return nil }

        let rawHandle = components[1]
        var normalized = (rawHandle.removingPercentEncoding ?? rawHandle)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if normalized.hasPrefix("@") { normalized.removeFirst() }
        guard !normalized.isEmpty else { return nil }
        return normalized.lowercased()
    }

    nonisolated static func blueskyProfileURLString(forHandle handle: String) -> String? {
        var normalized = handle.trimmingCharacters(in: .whitespacesAndNewlines)
        if normalized.hasPrefix("@") { normalized.removeFirst() }
        guard !normalized.isEmpty else { return nil }
        return "https://bsky.app/profile/\(normalized)"
    }

    private func loadCachedAndRefreshIfNeeded() async {
        if let cached = await Task.detached(priority: .utility, operation: { [configURL] in
            Self.loadCachedFilterSet(configURL: configURL)
        }).value {
            apply(filters: cached)
        }
        await refreshIfNeeded(force: filters == nil)
    }

    private func apply(filters: ShinigamiEyesFilterSet) {
        self.filters = filters
        self.version = filters.version
        self.cache.removeAll()
        self.lastUpdateCheck = Date()
    }

    func refreshIfNeeded(force: Bool = false) async {
        guard isEnabled else { return }
        if !force, let last = lastUpdateCheck, Date().timeIntervalSince(last) < updateInterval {
            return
        }
        do {
            let set = try await Task.detached(priority: .utility, operation: { [configURL] in
                try await Self.fetchAndCacheFilterSet(configURL: configURL, currentVersion: nil)
            }).value
            guard isEnabled else { return }
            if let set {
                apply(filters: set)
            } else {
                lastUpdateCheck = Date()
            }
        } catch {
            lastUpdateCheck = Date()
        }
    }

    private nonisolated static func cacheDirectory() -> URL {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser
        return support.appendingPathComponent("Sunset", isDirectory: true)
            .appendingPathComponent("ShinigamiEyes", isDirectory: true)
    }

    private nonisolated static func configCacheURL() -> URL {
        cacheDirectory().appendingPathComponent("configuration.json")
    }

    private nonisolated static func bloomCacheURL(kind: String, version: Int) -> URL {
        cacheDirectory().appendingPathComponent("bloomfilter_\(version)_\(kind).dat")
    }

    private nonisolated static func ensureCacheDirectory() {
        try? FileManager.default.createDirectory(at: cacheDirectory(), withIntermediateDirectories: true)
    }

    private nonisolated static func loadCachedFilterSet(configURL: URL) -> ShinigamiEyesFilterSet? {
        let configData: Data
        if let data = try? Data(contentsOf: configCacheURL()) {
            configData = data
        } else {
            return nil
        }
        guard let config = try? JSONDecoder().decode(ShinigamiEyesConfig.self, from: configData) else {
            return nil
        }
        return loadFilterSetFromCache(version: config.bloomVersion)
    }

    private nonisolated static func loadFilterSetFromCache(version: Int) -> ShinigamiEyesFilterSet? {
        let tfURL = bloomCacheURL(kind: "tfriendly", version: version)
        let tpURL = bloomCacheURL(kind: "transphobic", version: version)
        guard let tfData = try? Data(contentsOf: tfURL),
              let tpData = try? Data(contentsOf: tpURL),
              let tf = combinedFilter(from: tfData, label: .tfriendly),
              let tp = combinedFilter(from: tpData, label: .transphobic) else {
            return nil
        }
        return ShinigamiEyesFilterSet(version: version, transphobic: tp, tfriendly: tf)
    }

    private nonisolated static func fetchAndCacheFilterSet(configURL: URL, currentVersion: Int?) async throws -> ShinigamiEyesFilterSet? {
        ensureCacheDirectory()
        var request = URLRequest(url: configURL)
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.timeoutInterval = 20
        let (configData, _) = try await URLSession.shared.data(for: request)
        guard let config = try? JSONDecoder().decode(ShinigamiEyesConfig.self, from: configData) else {
            return nil
        }

        // Write the config before version checks.
        try? configData.write(to: configCacheURL(), options: .atomic)

        if let currentVersion, config.bloomVersion < currentVersion, !config.acceptsDowngrades {
            return nil
        }

        if let cached = loadFilterSetFromCache(version: config.bloomVersion) {
            return cached
        }

        let tfURLString = config.tfriendly.replacingOccurrences(of: "%VERSION%", with: String(config.bloomVersion))
        let tpURLString = config.transphobic.replacingOccurrences(of: "%VERSION%", with: String(config.bloomVersion))
        guard let tfRemote = URL(string: tfURLString),
              let tpRemote = URL(string: tpURLString) else { return nil }

        async let tfDataResult = download(url: tfRemote)
        async let tpDataResult = download(url: tpRemote)
        let tfData = try await tfDataResult
        let tpData = try await tpDataResult

        guard let tf = combinedFilter(from: tfData, label: .tfriendly),
              let tp = combinedFilter(from: tpData, label: .transphobic) else {
            return nil
        }

        try? tfData.write(to: bloomCacheURL(kind: "tfriendly", version: config.bloomVersion), options: .atomic)
        try? tpData.write(to: bloomCacheURL(kind: "transphobic", version: config.bloomVersion), options: .atomic)

        return ShinigamiEyesFilterSet(version: config.bloomVersion, transphobic: tp, tfriendly: tf)
    }

    private nonisolated static func download(url: URL) async throws -> Data {
        var request = URLRequest(url: url)
        request.timeoutInterval = 30
        request.cachePolicy = .reloadIgnoringLocalCacheData
        let (data, response) = try await URLSession.shared.data(for: request)
        if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            throw URLError(.badServerResponse)
        }
        return data
    }

    private nonisolated static func combinedFilter(from data: Data, label: ShinigamiEyesLabel) -> ShinigamiEyesCombinedFilter? {
        // Extension expects 1419972 bytes. Part 0 is 287552 bytes (k=20), part 1 is the rest (k=21).
        let expectedSize = 1_419_972
        let part0Bytes = 287_552
        guard data.count == expectedSize else { return nil }
        let part0Data = data.subdata(in: 0..<part0Bytes)
        let part1Data = data.subdata(in: part0Bytes..<data.count)
        guard let part0 = bloomFilter(from: part0Data, k: 20),
              let part1 = bloomFilter(from: part1Data, k: 21) else { return nil }
        return ShinigamiEyesCombinedFilter(name: label, parts: [part0, part1])
    }

    private nonisolated static func bloomFilter(from data: Data, k: Int) -> ShinigamiEyesBloomFilter? {
        guard data.count % 4 == 0 else { return nil }
        let count = data.count / 4
        var buckets = [Int32](repeating: 0, count: count)
        _ = buckets.withUnsafeMutableBytes { dest in
            data.copyBytes(to: dest)
        }
        return ShinigamiEyesBloomFilter(buckets: buckets, k: k)
    }
}

extension View {
    func shinigamiEyesNameColor(for handle: String?, fallback: Color = Theme.textPrimary) -> some View {
        modifier(ShinigamiEyesNameColorModifier(handle: handle, fallback: fallback))
    }

    @ViewBuilder
    func shinigamiEyesMarkContextMenu(for account: Account?, enabled: Bool = true) -> some View {
        if enabled, let account {
            self.contextMenu {
                ShinigamiEyesMarkMenuItems(handle: account.handle, displayName: account.name)
            }
        } else {
            self
        }
    }

    @ViewBuilder
    func shinigamiEyesMarkContextMenu(handle: String?, displayName: String? = nil, enabled: Bool = true) -> some View {
        if enabled, let handle, !handle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            self.contextMenu {
                ShinigamiEyesMarkMenuItems(handle: handle, displayName: displayName ?? "@\(handle)")
            }
        } else {
            self
        }
    }
}

struct ShinigamiEyesMarkMenuItems: View {
    let handle: String
    let displayName: String
    @ObservedObject private var store = ShinigamiEyesStore.shared

    private var current: ShinigamiEyesLabel? {
        store.label(forHandle: handle)
    }

    var body: some View {
        if store.isEnabled {
            Section("Shinigami Eyes") {
                Button {
                    store.mark(handle: handle, as: .transphobic)
                } label: {
                    Label("Mark as anti-trans", systemImage: current == .transphobic ? "checkmark" : "exclamationmark.triangle")
                }

                Button {
                    store.mark(handle: handle, as: .tfriendly)
                } label: {
                    Label("Mark as trans-friendly", systemImage: current == .tfriendly ? "checkmark" : "hand.thumbsup")
                }

                if store.hasLocalOverride(forHandle: handle) || current != nil {
                    Button("Clear label") {
                        store.mark(handle: handle, as: nil)
                    }
                }
            }
        }
    }
}

struct ProfileActionsMenu: View {
    let account: Account
    var hasPrivateNote: Bool = false
    var onEditPrivateNote: (() -> Void)? = nil
    @EnvironmentObject private var store: AppStore
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var live: LiveDataController
    @EnvironmentObject private var windows: WindowCoordinator
    @ObservedObject private var shinigamiEyes = ShinigamiEyesStore.shared
    @ObservedObject private var notes = AccountNotesStore.shared
    @ObservedObject private var serverModeration = ServerModerationStore.shared
    @AppStorage(DefaultsKey.moderationMode) private var moderationMode = "server"

    private var current: Account {
        store.profileAccount(for: account.handle) ?? account
    }

    private var profileURL: URL? {
        let domain = SkeetLinkSettings.normalizedDomain(model.skeetLinkDomain)
        let handle = current.handle
            .trimmingCharacters(in: CharacterSet(charactersIn: "@"))
            .lowercased()
        guard !handle.isEmpty else { return nil }
        return URL(string: "https://\(domain)/profile/\(handle)")
    }

    private var isMuted: Bool {
        MuteFilterStore.shared.isMuted(current)
    }

    private var isServerMuted: Bool {
        serverModeration.isMuted(current)
    }

    private var isServerBlocked: Bool {
        serverModeration.isBlocked(current)
    }

    var body: some View {
        Menu {
            Button {
                model.openAboutAccount(current)
            } label: {
                Label("About this account", systemImage: "info.circle")
            }

            Button {
                windows.openAddToList(account: current)
            } label: {
                Label("Add/remove from Lists", systemImage: "list.badge.plus")
            }

            Button {
                windows.openUserLists(account: current)
            } label: {
                Label("View Lists", systemImage: "list.bullet.rectangle")
            }

            if let onEditPrivateNote {
                Button {
                    onEditPrivateNote()
                } label: {
                    Label(
                        hasPrivateNote ? "Edit Private Note" : "Add Private Note",
                        systemImage: "note.text"
                    )
                }

                if hasPrivateNote {
                    Button(role: .destructive) {
                        notes.setNote("", for: current.handle)
                        model.showToast("Private note removed")
                    } label: {
                        Label("Remove Private Note", systemImage: "trash")
                    }
                }
            }

            Divider()

            if let profileURL {
                ShareLink(item: profileURL) {
                    Label("Share @\(current.handle) via…", systemImage: "square.and.arrow.up")
                }

                Button {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(profileURL.absoluteString, forType: .string)
                    model.showToast("Profile link copied")
                } label: {
                    Label("Copy link to profile", systemImage: "link")
                }

                Button {
                    windows.openDirectMessage(prefilledText: profileURL.absoluteString)
                } label: {
                    Label("Share as Direct Message", systemImage: "paperplane")
                }
            }

            Divider()

            Button {
                Task { await live.archiveAccountData(account: current) }
            } label: {
                Label("Archive Account to Local DB", systemImage: "archivebox")
            }

            Button {
                Task { await live.exportProfileSkeetsCSV(account: current) }
            } label: {
                Label("Export Skeets as CSV…", systemImage: "square.and.arrow.down")
            }

            Button {
                Task { await live.exportConnectionsCSV(account: current, tab: .followers) }
            } label: {
                Label("Export Followers as CSV…", systemImage: "person.2")
            }

            Button {
                Task { await live.exportConnectionsCSV(account: current, tab: .following) }
            } label: {
                Label("Export Following as CSV…", systemImage: "person.2")
            }

            Divider()

            Button {
                if moderationMode == "server" {
                    Task {
                        await live.setServerMute(
                            current,
                            muted: !isServerMuted,
                            model: model
                        )
                    }
                } else if isMuted {
                    if let filter = MuteFilterStore.shared.filters.first(where: {
                        $0.kind == .account
                            && $0.value.caseInsensitiveCompare(current.handle) == .orderedSame
                    }) {
                        MuteFilterStore.shared.remove(filter)
                        model.showToast("Unmuted @\(current.handle)")
                    }
                } else {
                    MuteFilterStore.shared.add(kind: .account, value: current.handle)
                    model.showToast("Muted @\(current.handle)")
                }
            } label: {
                let muted = moderationMode == "server" ? isServerMuted : isMuted
                Label(
                    muted ? "Unmute @\(current.handle)" : "Mute @\(current.handle)",
                    systemImage: muted ? "speaker.wave.2" : "speaker.slash"
                )
            }

            Button(role: isServerBlocked ? nil : .destructive) {
                Task {
                    if isServerBlocked {
                        await live.unblockUser(current, model: model)
                    } else {
                        await live.blockUser(current, model: model)
                    }
                }
            } label: {
                Label(
                    isServerBlocked ? "Unblock @\(current.handle)" : "Block @\(current.handle)",
                    systemImage: isServerBlocked ? "hand.raised.slash" : "hand.raised"
                )
            }

            if shinigamiEyes.isEnabled {
                Divider()

                Section("Shinigami Eyes") {
                    Button {
                        shinigamiEyes.mark(handle: current.handle, as: .transphobic)
                        model.showToast("Marked @\(current.handle) as anti-trans")
                    } label: {
                        Label("Mark as anti-trans", systemImage: shinigamiEyes.label(forHandle: current.handle) == .transphobic ? "checkmark" : "exclamationmark.triangle")
                    }

                    Button {
                        shinigamiEyes.mark(handle: current.handle, as: .tfriendly)
                        model.showToast("Marked @\(current.handle) as trans-friendly")
                    } label: {
                        Label("Mark as trans-friendly", systemImage: shinigamiEyes.label(forHandle: current.handle) == .tfriendly ? "checkmark" : "hand.thumbsup")
                    }

                    if shinigamiEyes.hasLocalOverride(forHandle: current.handle)
                        || shinigamiEyes.label(forHandle: current.handle) != nil {
                        Button("Clear label") {
                            shinigamiEyes.mark(handle: current.handle, as: nil)
                            model.showToast("Cleared label for @\(current.handle)")
                        }
                    }
                }
            }
        } label: {
            Image(systemName: "ellipsis")
                .font(.system(size: 14, weight: .semibold))
                .foregroundColor(Theme.textPrimary)
                .frame(width: 32, height: 32)
                .background(Circle().fill(Theme.textPrimary.opacity(0.08)))
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("More actions")
    }
}

private struct ShinigamiEyesNameColorModifier: ViewModifier {
    let handle: String?
    let fallback: Color
    @ObservedObject private var store = ShinigamiEyesStore.shared

    func body(content: Content) -> some View {
        let label = handle.flatMap { store.label(forHandle: $0) }
        content.foregroundStyle(label?.color ?? fallback)
    }
}
