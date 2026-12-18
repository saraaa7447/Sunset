import AppKit
import Foundation
import SwiftUI

enum Panel: Int, CaseIterable, Identifiable, Codable {
    case home
    case explore
    case notifications
    case messages
    case bookmarks
    case lists
    case profile
    case more

    var id: Int { rawValue }

    var title: String {
        switch self {
        case .home: return "Home"
        case .explore: return "Explore"
        case .notifications: return "Notifications"
        case .messages: return "Chat"
        case .bookmarks: return "Saved"
        case .lists: return "Lists"
        case .profile: return "Profile"
        case .more: return "More"
        }
    }

    var icon: String {
        switch self {
        case .home: return "house"
        case .explore: return "magnifyingglass"
        case .notifications: return "bell"
        case .messages: return "envelope"
        case .bookmarks: return "bookmark"
        case .lists: return "list.bullet"
        case .profile: return "person"
        case .more: return "ellipsis.circle"
        }
    }
}

enum HomeFeed: String, Codable, Equatable {
    case forYou
    case following
}

enum HomeTimelineTab: Hashable, Codable {
    case forYou
    case following
    case savedSearch(UUID)

    var defaultFeed: HomeFeed? {
        switch self {
        case .forYou: return .forYou
        case .following: return .following
        case .savedSearch: return nil
        }
    }
}

enum ProfileTab: String, CaseIterable, Identifiable, Codable {
    case skeets
    case reskeets
    case replies
    case media
    case likes

    var id: String { rawValue }

    var title: String {
        switch self {
        case .skeets: return "Skeets"
        case .reskeets: return "Reskeets"
        case .replies: return "Replies"
        case .media: return "Media"
        case .likes: return "Likes"
        }
    }

    var bridgeType: String {
        switch self {
        case .skeets: return "Skeets"
        case .reskeets: return "Reskeets"
        case .replies: return "Replies"
        case .media: return "Media"
        case .likes: return "Likes"
        }
    }
}

enum ProfileConnectionsTab: String, CaseIterable, Identifiable, Codable, Hashable, Sendable {
    case following
    case followers
    case followersYouKnow = "followersyouknow"
    case unfollowers
    case onLists = "onlists"
    case blockedBy = "blockedby"

    var id: String { rawValue }

    init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        switch raw {
        case "blocklists":
            // `blocklists` decodes to On lists, which covers user and
            // moderation lists.
            self = .onLists
        default:
            self = ProfileConnectionsTab(rawValue: raw) ?? .following
        }
    }

    static func visibleTabs(isOwnAccount: Bool) -> [ProfileConnectionsTab] {
        isOwnAccount ? allCases : allCases.filter { $0 != .unfollowers }
    }

    var title: String {
        switch self {
        case .followers: return "Followers"
        case .following: return "Following"
        case .followersYouKnow: return "Followers you know"
        case .unfollowers: return "Unfollowers"
        case .onLists: return "On lists"
        case .blockedBy: return "Blocked by"
        }
    }

    var isAccountList: Bool {
        self == .followers || self == .following || self == .followersYouKnow
    }

    var loadingText: String {
        switch self {
        case .followers: return "Loading followers…"
        case .following: return "Loading following…"
        case .followersYouKnow: return "Loading followers you know…"
        case .unfollowers: return "Reading local snapshot…"
        case .onLists: return "Loading public list membership…"
        case .blockedBy: return "Loading public blocks…"
        }
    }

    var emptyTitle: String {
        switch self {
        case .followers: return "No followers yet"
        case .following: return "Not following anyone yet"
        case .followersYouKnow: return "No followers you know"
        case .unfollowers: return "No unfollowers recorded"
        case .onLists: return "Not on any public lists"
        case .blockedBy: return "No public blocks found"
        }
    }

    var emptyIcon: String {
        switch self {
        case .followers: return "person.2"
        case .following: return "person.crop.circle.badge.checkmark"
        case .followersYouKnow: return "person.2.wave.2"
        case .unfollowers: return "person.badge.minus"
        case .onLists: return "list.bullet"
        case .blockedBy: return "hand.raised.slash"
        }
    }

    var sourceNote: String {
        switch self {
        case .followers, .following, .followersYouKnow:
            return ""
        case .unfollowers:
            return "Recorded on this Mac from local follower snapshots. Never used for sign-in, follows, blocks, or access decisions."
        case .onLists, .blockedBy:
            return "Public index data from Skylens. It can be incomplete and is never used for blocking or access decisions."
        }
    }
}

enum ExploreSearchTab: String, CaseIterable, Identifiable, Codable, Hashable, Sendable {
    case top
    case latest
    case people
    case media

    var id: String { rawValue }

    var title: String {
        switch self {
        case .top: return "Top"
        case .latest: return "Latest"
        case .people: return "People"
        case .media: return "Media"
        }
    }

    /// Only People renders accounts, the other tabs use skeet rows.
    var usesAccounts: Bool { self == .people }
}

/// A trend from the best-effort `app.bsky.unspecced.getTrendingTopics`
/// endpoint. Optional fields keep partial responses decodable.
struct ExploreTrend: Identifiable, Hashable, Codable, Sendable {
    let id: String
    let name: String
    let topic: String
    let link: String?
    let description: String?
    let postsCount: Int

    init(
        id: String,
        name: String,
        topic: String,
        link: String? = nil,
        description: String? = nil,
        postsCount: Int = 0
    ) {
        self.id = id
        self.name = name
        self.topic = topic
        self.link = link
        self.description = description
        self.postsCount = postsCount
    }
}

enum ProfileConnectionEntryKind: String, Codable, Sendable {
    case account
    case list
}

/// One row on a public connections tab, either an account or a list.
/// Optional fields keep partial cached payloads decodable.
struct ProfileConnectionEntry: Identifiable, Hashable, Codable, Sendable {
    let id: String
    let kind: ProfileConnectionEntryKind
    let did: String
    let handle: String
    let displayName: String
    let avatarURL: URL?
    let listURI: String
    let listName: String
    let listPurpose: String
    let listOwnerHandle: String
    let listDescription: String
    let recordTime: String
    let status: String
    let source: String

    private enum CodingKeys: String, CodingKey {
        case id
        case kind
        case did
        case handle
        case displayName = "display_name"
        case avatarURL = "avatar_url"
        case listURI = "list_uri"
        case listName = "list_name"
        case listPurpose = "list_purpose"
        case listOwnerHandle = "list_owner_handle"
        case listDescription = "list_description"
        case recordTime = "record_time"
        case status
        case source
    }

    init(
        id: String,
        kind: ProfileConnectionEntryKind,
        did: String = "",
        handle: String = "",
        displayName: String = "",
        avatarURL: URL? = nil,
        listURI: String = "",
        listName: String = "",
        listPurpose: String = "",
        listOwnerHandle: String = "",
        listDescription: String = "",
        recordTime: String = "",
        status: String = "",
        source: String = ""
    ) {
        self.id = id
        self.kind = kind
        self.did = did
        self.handle = handle
        self.displayName = displayName
        self.avatarURL = avatarURL
        self.listURI = listURI
        self.listName = listName
        self.listPurpose = listPurpose
        self.listOwnerHandle = listOwnerHandle
        self.listDescription = listDescription
        self.recordTime = recordTime
        self.status = status
        self.source = source
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        kind = (try c.decodeIfPresent(ProfileConnectionEntryKind.self, forKey: .kind)) ?? .account
        did = try c.decodeIfPresent(String.self, forKey: .did) ?? ""
        handle = try c.decodeIfPresent(String.self, forKey: .handle) ?? ""
        displayName = try c.decodeIfPresent(String.self, forKey: .displayName) ?? ""
        avatarURL = try c.decodeIfPresent(URL.self, forKey: .avatarURL)
        listURI = try c.decodeIfPresent(String.self, forKey: .listURI) ?? ""
        listName = try c.decodeIfPresent(String.self, forKey: .listName) ?? ""
        listPurpose = try c.decodeIfPresent(String.self, forKey: .listPurpose) ?? ""
        listOwnerHandle = try c.decodeIfPresent(String.self, forKey: .listOwnerHandle) ?? ""
        listDescription = try c.decodeIfPresent(String.self, forKey: .listDescription) ?? ""
        recordTime = try c.decodeIfPresent(String.self, forKey: .recordTime) ?? ""
        status = try c.decodeIfPresent(String.self, forKey: .status) ?? ""
        source = try c.decodeIfPresent(String.self, forKey: .source) ?? ""
        let fallbackID = kind == .list ? listURI : did
        id = try c.decodeIfPresent(String.self, forKey: .id) ?? fallbackID
    }

    var account: Account? {
        guard kind == .account, !did.isEmpty else { return nil }
        return Account(
            id: did,
            name: displayName.isEmpty ? (handle.isEmpty ? did : handle) : displayName,
            handle: handle.isEmpty ? did : handle,
            avatarURL: avatarURL
        )
    }

    var title: String {
        switch kind {
        case .account:
            return displayName.isEmpty ? (handle.isEmpty ? did : handle) : displayName
        case .list:
            return listName.isEmpty ? "Unnamed list" : listName
        }
    }

    var isModerationList: Bool {
        listPurpose.lowercased().contains("modlist")
    }

    var listTypeLabel: String {
        isModerationList ? "Moderation list" : "User list"
    }

    var subtitle: String {
        switch kind {
        case .account:
            if handle.isEmpty || handle == did { return did }
            return "@\(handle)"
        case .list:
            return listOwnerHandle
        }
    }

    var listLink: URL? {
        guard !listURI.isEmpty else { return nil }
        let parts = listURI.split(separator: "/").map(String.init)
        guard parts.count >= 5 else { return nil }
        let owner = parts[2]
        let rkey = parts[4]
        return URL(string: "https://bsky.app/profile/\(owner)/lists/\(rkey)")
    }

    var date: Date? {
        guard !recordTime.isEmpty else { return nil }
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.date(from: recordTime)
            ?? ISO8601DateFormatter().date(from: recordTime)
    }
}

struct ProfileConnectionResultInfo: Codable, Hashable, Sendable {
    var source: String
    var available: Bool
    var partial: Bool
    var errorMessage: String?
    var total: Int?

    init(
        source: String = "",
        available: Bool = true,
        partial: Bool = false,
        errorMessage: String? = nil,
        total: Int? = nil
    ) {
        self.source = source
        self.available = available
        self.partial = partial
        self.errorMessage = errorMessage
        self.total = total
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        source = try c.decodeIfPresent(String.self, forKey: .source) ?? ""
        available = try c.decodeIfPresent(Bool.self, forKey: .available) ?? true
        partial = try c.decodeIfPresent(Bool.self, forKey: .partial) ?? false
        errorMessage = try c.decodeIfPresent(String.self, forKey: .errorMessage)
        total = try c.decodeIfPresent(Int.self, forKey: .total)
    }
}

struct ProfileConnectionsSelection: Hashable, Codable, Sendable {
    var account: Account
    var tab: ProfileConnectionsTab
}

enum NotificationFilter: String, CaseIterable, Identifiable, Codable {
    case all
    case peopleIFollow = "people_i_follow"
    case replies
    case follows
    case postAlerts = "post_alerts"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .all: return "All"
        case .peopleIFollow: return "People I follow"
        case .replies: return "Replies"
        case .follows: return "Follows"
        case .postAlerts: return "Post alerts"
        }
    }

    var bridgeType: String { rawValue }

    /// Maps `mentions` and `verified` to All.
    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let raw = try container.decode(String.self)
        switch raw {
        case "mentions", "verified":
            self = .all
        default:
            self = NotificationFilter(rawValue: raw) ?? .all
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}

struct ProfileLink: Identifiable, Hashable, Codable, Sendable {
    let id: String
    let title: String
    let url: URL
    var iconURL: URL?
}

struct Account: Identifiable, Hashable, Codable, Sendable {
    let id: String
    let name: String
    let handle: String
    let initials: String
    let avatarHex: UInt32
    let isVerified: Bool
    var bio: String
    var following: Int
    var followers: Int
    var isFollowing: Bool
    /// Optional so cached accounts without this field still decode.
    var isFollowedBy: Bool?
    var avatarURL: URL?
    var bannerURL: URL?
    /// Optional so cached accounts without this field still decode.
    var website: String?
    /// Bluesky profile pronouns, nil when missing from a cached account.
    var pronouns: String?
    /// Bluesky profile links shown under the bio, empty when missing.
    var profileLinks: [ProfileLink] = []

    init(
        id: String = UUID().uuidString,
        name: String,
        handle: String,
        initials: String? = nil,
        avatarHex: UInt32 = 0x0085FF,
        isVerified: Bool = false,
        bio: String = "",
        following: Int = 0,
        followers: Int = 0,
        isFollowing: Bool = false,
        isFollowedBy: Bool? = nil,
        avatarURL: URL? = nil,
        bannerURL: URL? = nil,
        website: String? = nil,
        pronouns: String? = nil,
        profileLinks: [ProfileLink] = []
    ) {
        self.id = id
        self.name = name
        self.handle = handle
        self.initials = initials ?? Account.initials(for: name)
        self.avatarHex = avatarHex
        self.isVerified = isVerified
        self.bio = bio
        self.following = following
        self.followers = followers
        self.isFollowing = isFollowing
        self.isFollowedBy = isFollowedBy
        self.avatarURL = avatarURL
        self.bannerURL = bannerURL
        self.website = website
        self.pronouns = pronouns
        self.profileLinks = profileLinks
    }

    var avatarColor: Color { Color(hex: avatarHex) }

    var followsYou: Bool { isFollowedBy ?? false }

    /// Shown only if the signed-in account has not loaded yet. The main UI
    /// stays behind the login screen while this is current.
    static let placeholder = Account(
        id: "signed-out",
        name: "Not signed in",
        handle: "signedout",
        initials: "?",
        avatarHex: 0x536471
    )

    static func initials(for name: String) -> String {
        let parts = name.split(separator: " ").prefix(2)
        let letters = parts.compactMap { $0.first }.map(String.init).joined()
        return letters.isEmpty ? "?" : letters.uppercased()
    }
}

enum MediaKind: String, Hashable, Codable {
    case photo
    case video
    case gif

    var isPlayable: Bool {
        self != .photo
    }
}

struct Media: Identifiable, Hashable, Codable, Sendable {
    let mediaID: String?
    let kind: MediaKind
    let symbolName: String
    let hex: UInt32
    let caption: String?
    let url: URL?
    let playbackURL: URL?
    let altText: String?
    let isSensitive: Bool
    let width: Int?
    let height: Int?
    let durationMilliseconds: Int?

    init(
        mediaID: String? = nil,
        kind: MediaKind = .photo,
        symbolName: String,
        hex: UInt32,
        caption: String? = nil,
        url: URL? = nil,
        playbackURL: URL? = nil,
        altText: String? = nil,
        isSensitive: Bool = false,
        width: Int? = nil,
        height: Int? = nil,
        durationMilliseconds: Int? = nil
    ) {
        self.mediaID = mediaID
        self.kind = kind
        self.symbolName = symbolName
        self.hex = hex
        self.caption = caption
        self.url = url
        self.playbackURL = playbackURL
        self.altText = altText
        self.isSensitive = isSensitive
        self.width = width
        self.height = height
        self.durationMilliseconds = durationMilliseconds
    }

    var id: String {
        mediaID
            ?? playbackURL?.absoluteString
            ?? url?.absoluteString
            ?? "\(symbolName)-\(hex)-\(caption ?? "")"
    }

    var color: Color { Color(hex: hex) }

    var isPlayable: Bool {
        kind.isPlayable && playbackURL != nil
    }

    var durationLabel: String? {
        guard let durationMilliseconds, durationMilliseconds > 0 else { return nil }
        let totalSeconds = max(1, durationMilliseconds / 1_000)
        return String(format: "%d:%02d", totalSeconds / 60, totalSeconds % 60)
    }

    /// Aspect for drawing media without cropping. Missing dimensions use 16:9.
    var displayAspectRatio: CGFloat {
        guard let width, let height, width > 0, height > 0 else {
            return 16.0 / 9.0
        }
        return CGFloat(width) / CGFloat(height)
    }
}

struct SkeetLinkFacet: Hashable, Codable, Sendable {
    /// Byte offsets from the Bluesky record text.
    let start: Int
    let end: Int
    let url: URL
}

struct QuotedSkeet: Hashable, Codable, Sendable {
    let authorName: String
    let authorHandle: String
    let authorAvatarURL: URL?
    let authorIsVerified: Bool
    let createdAt: Date?
    let text: String
    var media: [Media]
    var isSensitive: Bool
    var statusID: String?
    let linkFacets: [SkeetLinkFacet]

    init(
        authorName: String,
        authorHandle: String,
        authorAvatarURL: URL? = nil,
        authorIsVerified: Bool = false,
        createdAt: Date? = nil,
        text: String,
        media: [Media] = [],
        isSensitive: Bool = false,
        statusID: String? = nil,
        linkFacets: [SkeetLinkFacet] = []
    ) {
        self.authorName = authorName
        self.authorHandle = authorHandle
        self.authorAvatarURL = authorAvatarURL
        self.authorIsVerified = authorIsVerified
        self.createdAt = createdAt
        self.text = text
        self.media = media
        self.isSensitive = isSensitive
        self.statusID = statusID
        self.linkFacets = linkFacets
    }

    private enum CodingKeys: String, CodingKey {
        case authorName
        case authorHandle
        case authorAvatarURL
        case authorIsVerified
        case createdAt
        case text
        case media
        case isSensitive
        case statusID
        case linkFacets
    }

    /// Missing media keys in a cached quote decode as empty instead of failing.
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        authorName = try container.decode(String.self, forKey: .authorName)
        authorHandle = try container.decode(String.self, forKey: .authorHandle)
        authorAvatarURL = try container.decodeIfPresent(URL.self, forKey: .authorAvatarURL)
        authorIsVerified = try container.decodeIfPresent(Bool.self, forKey: .authorIsVerified) ?? false
        createdAt = try container.decodeIfPresent(Date.self, forKey: .createdAt)
        text = try container.decode(String.self, forKey: .text)
        media = try container.decodeIfPresent([Media].self, forKey: .media) ?? []
        isSensitive = try container.decodeIfPresent(Bool.self, forKey: .isSensitive) ?? false
        statusID = try container.decodeIfPresent(String.self, forKey: .statusID)
        linkFacets = try container.decodeIfPresent([SkeetLinkFacet].self, forKey: .linkFacets) ?? []
    }

    var authorAccount: Account {
        Account(
            id: authorHandle,
            name: authorName,
            handle: authorHandle,
            avatarHex: stableHex(for: authorHandle),
            isVerified: authorIsVerified,
            avatarURL: authorAvatarURL
        )
    }

    var displayText: String {
        SkeetText.displayText(text, hasMedia: !media.isEmpty)
    }

    var placeholderSkeet: Skeet? {
        placeholderSkeet(account: nil)
    }

    func placeholderSkeet(account: Account?) -> Skeet? {
        guard let statusID, !statusID.isEmpty else { return nil }
        let author = account ?? authorAccount
        return Skeet(
            id: statusID,
            statusID: statusID,
            author: author,
            text: text,
            date: createdAt ?? Date(),
            media: media,
            languageCode: nil,
            linkFacets: linkFacets,
            isSensitive: isSensitive
        )
    }

    var urlString: String? {
        guard let statusID, !statusID.isEmpty else { return nil }
        let handle = authorHandle.trimmingCharacters(in: CharacterSet(charactersIn: "@"))
        let skeetID = String(statusID.split(separator: "|", maxSplits: 1).first ?? Substring(statusID))
        let recordKey: String
        if skeetID.hasPrefix("at://") {
            recordKey = String(skeetID.split(separator: "/").last ?? Substring(skeetID))
        } else if let range = skeetID.range(of: "/post/") {
            recordKey = String(skeetID[range.upperBound...])
        } else {
            recordKey = skeetID
        }
        return "https://bsky.app/profile/\(handle)/post/\(recordKey)"
    }
}

enum SkeetText {
    /// Skeets with media carry a trailing `https://t.co/...` link. The app
    /// draws the media itself, so trim that link from the visible body.
    static func displayText(_ text: String, hasMedia: Bool) -> String {
        guard hasMedia else { return text }

        var result = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let pattern = #"(?:^|\s)https?://t\.co/[A-Za-z0-9]+\s*$"#
        while let range = result.range(of: pattern, options: .regularExpression) {
            result.removeSubrange(range)
            result = result.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return result
    }
}

struct SkeetPoll: Codable, Hashable, Sendable {
    var choices: [String]
    var durationMinutes: Int

    var normalizedChoices: [String] {
        choices
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }
}

struct CommunityNote: Hashable, Codable, Sendable {
    let id: String
    let text: String
}

struct SkeetPollChoice: Identifiable, Hashable, Codable, Sendable {
    let number: String
    let label: String
    var count: Int

    var id: String { "\(number)-\(label)" }
}

struct SkeetPollInfo: Hashable, Codable, Sendable {
    let id: String
    let name: String
    var choices: [SkeetPollChoice]
    let durationMinutes: Int
    let endDate: Date?
    let lastUpdated: Date?
    var selectedChoice: String?
    var countsAreFinal: Bool

    var totalVotes: Int {
        choices.reduce(0) { $0 + max(0, $1.count) }
    }

    var hasEnded: Bool {
        if countsAreFinal { return true }
        guard let endDate else { return false }
        return endDate <= Date()
    }

    func percentage(for choice: SkeetPollChoice) -> Double {
        let total = totalVotes
        guard total > 0 else { return 0 }
        return Double(max(0, choice.count)) / Double(total)
    }

    func isSelected(_ choice: SkeetPollChoice) -> Bool {
        guard let selectedChoice else { return false }
        return selectedChoice == choice.number
            || selectedChoice == choice.label
    }
}

struct Skeet: Identifiable, Hashable, Codable, Sendable {
    let id: String
    let statusID: String
    let author: Account
    let text: String
    let date: Date
    var replyCount: Int
    /// Server-evaluated threadgate result: true when this viewer cannot reply.
    var replyDisabled: Bool
    var reskeetCount: Int
    var likeCount: Int
    var bookmarkCount: Int
    var isLiked: Bool
    var isReskeeted: Bool
    var isBookmarked: Bool
    let isReskeet: Bool
    let media: [Media]
    var poll: SkeetPollInfo?
    let quotedSkeet: QuotedSkeet?
    /// The skeet this status replies to, used by profile Replies rows to show
    /// the parent.
    var replyContext: QuotedSkeet?
    let communityNote: CommunityNote?
    let languageCode: String?
    let linkFacets: [SkeetLinkFacet]
    let replyToID: String?
    let replyToHandle: String?
    let linkURL: URL?
    let isSensitive: Bool
    let isEditEligible: Bool
    let editableUntil: Date?
    let editsRemaining: Int
    /// True when Bluesky returned a blocked placeholder for this skeet. A
    /// saved copy can still supply the content and author.
    var isBlocked: Bool
    /// Local archive metadata. Nil when missing from cached data.
    var deletedAt: Date?
    var deletedReason: String?

    init(
        id: String = UUID().uuidString,
        statusID: String? = nil,
        author: Account,
        text: String,
        date: Date = Date(),
        replyCount: Int = 0,
        replyDisabled: Bool = false,
        reskeetCount: Int = 0,
        likeCount: Int = 0,
        bookmarkCount: Int = 0,
        isLiked: Bool = false,
        isReskeeted: Bool = false,
        isBookmarked: Bool = false,
        isReskeet: Bool = false,
        media: [Media] = [],
        poll: SkeetPollInfo? = nil,
        quotedSkeet: QuotedSkeet? = nil,
        replyContext: QuotedSkeet? = nil,
        communityNote: CommunityNote? = nil,
        languageCode: String? = nil,
        linkFacets: [SkeetLinkFacet] = [],
        replyToID: String? = nil,
        replyToHandle: String? = nil,
        linkURL: URL? = nil,
        isSensitive: Bool = false,
        isEditEligible: Bool = false,
        editableUntil: Date? = nil,
        editsRemaining: Int = 0,
        isBlocked: Bool = false,
        deletedAt: Date? = nil,
        deletedReason: String? = nil
    ) {
        self.id = id
        self.statusID = statusID ?? id
        self.author = author
        self.text = text
        self.date = date
        self.replyCount = replyCount
        self.replyDisabled = replyDisabled
        self.reskeetCount = reskeetCount
        self.likeCount = likeCount
        self.bookmarkCount = bookmarkCount
        self.isLiked = isLiked
        self.isReskeeted = isReskeeted
        self.isBookmarked = isBookmarked
        self.isReskeet = isReskeet
        self.media = media
        self.poll = poll
        self.quotedSkeet = quotedSkeet
        self.replyContext = replyContext
        self.communityNote = communityNote
        self.languageCode = languageCode
        self.linkFacets = linkFacets
        self.replyToID = replyToID
        self.replyToHandle = replyToHandle
        self.linkURL = linkURL
        self.isSensitive = isSensitive
        self.isEditEligible = isEditEligible
        self.editableUntil = editableUntil
        self.editsRemaining = editsRemaining
        self.isBlocked = isBlocked
        self.deletedAt = deletedAt
        self.deletedReason = deletedReason
    }

    private enum CodingKeys: String, CodingKey {
        case id
        case statusID
        case author
        case text
        case date
        case replyCount
        case replyDisabled
        case reskeetCount
        case likeCount
        case bookmarkCount
        case isLiked
        case isReskeeted
        case isBookmarked
        case isReskeet
        case media
        case poll
        case quotedSkeet
        case replyContext
        case communityNote
        case languageCode
        case linkFacets
        case replyToID
        case replyToHandle
        case linkURL
        case isSensitive
        case isEditEligible
        case editableUntil
        case editsRemaining
        case isBlocked
        case deletedAt
        case deletedReason
    }

    /// Missing fields use the same defaults as the initializer.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let id = try c.decodeIfPresent(String.self, forKey: .id) ?? UUID().uuidString
        let statusID = try c.decodeIfPresent(String.self, forKey: .statusID)
        let author = try c.decode(Account.self, forKey: .author)
        let text = try c.decodeIfPresent(String.self, forKey: .text) ?? ""
        let date = try c.decodeIfPresent(Date.self, forKey: .date) ?? Date()
        let replyCount = try c.decodeIfPresent(Int.self, forKey: .replyCount) ?? 0
        let replyDisabled = try c.decodeIfPresent(Bool.self, forKey: .replyDisabled) ?? false
        let reskeetCount = try c.decodeIfPresent(Int.self, forKey: .reskeetCount) ?? 0
        let likeCount = try c.decodeIfPresent(Int.self, forKey: .likeCount) ?? 0
        let bookmarkCount = try c.decodeIfPresent(Int.self, forKey: .bookmarkCount) ?? 0
        let isLiked = try c.decodeIfPresent(Bool.self, forKey: .isLiked) ?? false
        let isReskeeted = try c.decodeIfPresent(Bool.self, forKey: .isReskeeted) ?? false
        let isBookmarked = try c.decodeIfPresent(Bool.self, forKey: .isBookmarked) ?? false
        let isReskeet = try c.decodeIfPresent(Bool.self, forKey: .isReskeet) ?? false
        let media = try c.decodeIfPresent([Media].self, forKey: .media) ?? []
        let poll = try c.decodeIfPresent(SkeetPollInfo.self, forKey: .poll)
        let quotedSkeet = try c.decodeIfPresent(QuotedSkeet.self, forKey: .quotedSkeet)
        let replyContext = try c.decodeIfPresent(QuotedSkeet.self, forKey: .replyContext)
        let communityNote = try c.decodeIfPresent(CommunityNote.self, forKey: .communityNote)
        let languageCode = try c.decodeIfPresent(String.self, forKey: .languageCode)
        let linkFacets = try c.decodeIfPresent([SkeetLinkFacet].self, forKey: .linkFacets) ?? []
        let replyToID = try c.decodeIfPresent(String.self, forKey: .replyToID)
        let replyToHandle = try c.decodeIfPresent(String.self, forKey: .replyToHandle)
        let linkURL = try c.decodeIfPresent(URL.self, forKey: .linkURL)
        let isSensitive = try c.decodeIfPresent(Bool.self, forKey: .isSensitive) ?? false
        let isEditEligible = try c.decodeIfPresent(Bool.self, forKey: .isEditEligible) ?? false
        let editableUntil = try c.decodeIfPresent(Date.self, forKey: .editableUntil)
        let editsRemaining = try c.decodeIfPresent(Int.self, forKey: .editsRemaining) ?? 0
        let isBlocked = try c.decodeIfPresent(Bool.self, forKey: .isBlocked) ?? false
        let deletedAt = try c.decodeIfPresent(Date.self, forKey: .deletedAt)
        let deletedReason = try c.decodeIfPresent(String.self, forKey: .deletedReason)

        self.init(
            id: id,
            statusID: statusID,
            author: author,
            text: text,
            date: date,
            replyCount: replyCount,
            replyDisabled: replyDisabled,
            reskeetCount: reskeetCount,
            likeCount: likeCount,
            bookmarkCount: bookmarkCount,
            isLiked: isLiked,
            isReskeeted: isReskeeted,
            isBookmarked: isBookmarked,
            isReskeet: isReskeet,
            media: media,
            poll: poll,
            quotedSkeet: quotedSkeet,
            replyContext: replyContext,
            communityNote: communityNote,
            languageCode: languageCode,
            linkFacets: linkFacets,
            replyToID: replyToID,
            replyToHandle: replyToHandle,
            linkURL: linkURL,
            isSensitive: isSensitive,
            isEditEligible: isEditEligible,
            editableUntil: editableUntil,
            editsRemaining: editsRemaining,
            isBlocked: isBlocked,
            deletedAt: deletedAt,
            deletedReason: deletedReason
        )
    }

    var displayText: String {
        SkeetText.displayText(text, hasMedia: !media.isEmpty)
    }
}

enum NotificationType: String, Hashable, Codable {
    case like
    case reskeet
    case quote
    case follow
    case mention
    case reply

    var icon: String {
        switch self {
        case .like: return "heart.fill"
        case .reskeet: return "arrow.2.squarepath"
        case .quote: return "quote.bubble"
        case .follow: return "person.badge.plus"
        case .mention: return "at"
        case .reply: return "bubble.left"
        }
    }

    var color: Color {
        switch self {
        case .like: return Theme.likeColor
        case .reskeet: return Theme.reskeetColor
        case .quote: return Theme.accent
        case .follow: return Theme.accent
        case .mention: return Theme.accent
        case .reply: return .secondary
        }
    }

    static func from(_ raw: String) -> NotificationType {
        switch raw.lowercased() {
        case "like", "favorite": return .like
        case "reskeet", "reskeeted": return .reskeet
        case "quote", "quoted": return .quote
        case "follow": return .follow
        case "mention": return .mention
        default: return .reply
        }
    }
}

struct NotificationItem: Identifiable, Hashable, Codable, Sendable {
    let id: String
    var type: NotificationType
    let actor: Account
    /// All accounts in this row. Bluesky sends one author per notification,
    /// so the bridge groups same-subject events before handing them to Swift.
    var actors: [Account]
    /// Original notification IDs rolled into this row. A grouped refresh uses
    /// them to drop ungrouped cache entries.
    var sourceIDs: [String]
    var text: String
    let date: Date
    var isRead: Bool
    let skeetID: String?
    /// Full subject skeet from the bridge. Cache entries may only have
    /// `skeetID`, so this is optional and filled on refresh.
    var skeet: Skeet?
    /// Incoming reply text for reply notifications, sometimes more reliable
    /// than `skeet`.
    var replyText: String?
    /// Skeet a reply answered, shown as compact context under the reply.
    var replyContext: QuotedSkeet?
    /// Subjects in a single-actor action group, newest first. The grouped row
    /// opens them as a timeline.
    var groupedSkeets: [Skeet]

    init(
        id: String,
        type: NotificationType,
        actor: Account,
        actors: [Account]? = nil,
        sourceIDs: [String]? = nil,
        text: String,
        date: Date,
        isRead: Bool,
        skeetID: String? = nil,
        skeet: Skeet? = nil,
        replyText: String? = nil,
        replyContext: QuotedSkeet? = nil,
        groupedSkeets: [Skeet] = []
    ) {
        self.id = id
        self.type = type
        self.actor = actor

        let cleanedActors = (actors ?? []).filter { !$0.id.isEmpty || !$0.handle.isEmpty }
        self.actors = cleanedActors.isEmpty
            ? [actor]
            : Array(cleanedActors.prefix(10))

        var seenIDs: Set<String> = []
        self.sourceIDs = ([id] + (sourceIDs ?? []).filter { !$0.isEmpty })
            .filter { seenIDs.insert($0).inserted }

        self.text = text
        self.date = date
        self.isRead = isRead
        self.skeetID = skeetID
        self.skeet = skeet
        self.replyText = replyText
        self.replyContext = replyContext
        self.groupedSkeets = groupedSkeets
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let id = try container.decode(String.self, forKey: .id)
        let type = try container.decode(NotificationType.self, forKey: .type)
        let actor = try container.decode(Account.self, forKey: .actor)
        let decodedActors = try container.decodeIfPresent([Account].self, forKey: .actors) ?? []
        let decodedSourceIDs = try container.decodeIfPresent([String].self, forKey: .sourceIDs) ?? []
        let text = try container.decode(String.self, forKey: .text)
        let date = try container.decode(Date.self, forKey: .date)
        let isRead = try container.decodeIfPresent(Bool.self, forKey: .isRead) ?? false
        let skeetID = try container.decodeIfPresent(String.self, forKey: .skeetID)
        let skeet = try container.decodeIfPresent(Skeet.self, forKey: .skeet)
        let replyText = try container.decodeIfPresent(String.self, forKey: .replyText)
        let replyContext = try container.decodeIfPresent(QuotedSkeet.self, forKey: .replyContext)
        let groupedSkeets = try container.decodeIfPresent([Skeet].self, forKey: .groupedSkeets) ?? []

        self.init(
            id: id,
            type: type,
            actor: actor,
            actors: decodedActors.isEmpty ? nil : decodedActors,
            sourceIDs: decodedSourceIDs.isEmpty ? nil : decodedSourceIDs,
            text: text,
            date: date,
            isRead: isRead,
            skeetID: skeetID,
            skeet: skeet,
            replyText: replyText,
            replyContext: replyContext,
            groupedSkeets: groupedSkeets
        )
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(type, forKey: .type)
        try container.encode(actor, forKey: .actor)
        try container.encode(actors, forKey: .actors)
        try container.encode(sourceIDs, forKey: .sourceIDs)
        try container.encode(text, forKey: .text)
        try container.encode(date, forKey: .date)
        try container.encode(isRead, forKey: .isRead)
        try container.encodeIfPresent(skeetID, forKey: .skeetID)
        try container.encodeIfPresent(skeet, forKey: .skeet)
        try container.encodeIfPresent(replyText, forKey: .replyText)
        try container.encodeIfPresent(replyContext, forKey: .replyContext)
        try container.encode(groupedSkeets, forKey: .groupedSkeets)
    }

    private enum CodingKeys: String, CodingKey {
        case id
        case type
        case actor
        case actors
        case sourceIDs
        case text
        case date
        case isRead
        case skeetID
        case skeet
        case replyText
        case replyContext
        case groupedSkeets
    }

    /// Server copy includes the actor's name. Normalize cached wording here.
    var displayText: String { NotificationText.normalized(text) }

    var isActionGroup: Bool { groupedSkeets.count > 1 }

    /// Grouped summaries like "liked 2 of your skeets" hide the single-skeet card.
    var hidesSkeetContent: Bool {
        isActionGroup || NotificationText.mentionsMultipleSkeets(text)
    }
}

enum NotificationText {
    /// Notification copy uses lowercase Bluesky nouns. Normalize cached wording
    /// without touching names or handles.
    static func normalized(_ text: String) -> String {
        guard text.range(of: "skeet", options: .caseInsensitive) != nil else {
            return text
        }
        var result = text
        // Cached rows can use a longer reskeet phrasing.
        result = result.replacingOccurrences(
            of: "liked a reskeet of your skeet",
            with: "liked your reskeet",
            options: [.caseInsensitive]
        )
        result = result.replacingOccurrences(
            of: "reskeeted a reskeet of your skeet",
            with: "reskeeted your reskeet",
            options: [.caseInsensitive]
        )
        // Longest variants first so `reskeet` runs before `skeet`.
        for word in ["reskeeted", "reskeets", "reskeet", "skeeted", "skeets", "skeet"] {
            result = result.replacingOccurrences(
                of: word, with: word, options: [.caseInsensitive]
            )
        }
        return result
    }

    private static let multipleSkeetRegexes: [NSRegularExpression] = [
        #"\b(\d+)\s+of\s+your\s+skeets?\b"#,
        #"\byour\s+(\d+)\s+skeets?\b"#,
    ].compactMap { try? NSRegularExpression(pattern: $0, options: .caseInsensitive) }

    static func mentionsMultipleSkeets(_ text: String) -> Bool {
        guard text.range(of: "skeet", options: .caseInsensitive) != nil else {
            return false
        }
        let value = normalized(text)
        let range = NSRange(value.startIndex..., in: value)

        for regex in multipleSkeetRegexes {
            guard let match = regex.firstMatch(in: value, options: [], range: range),
                  match.numberOfRanges > 1,
                  let numberRange = Range(match.range(at: 1), in: value),
                  let count = Int(value[numberRange]) else {
                continue
            }
            return count > 1
        }
        return false
    }
}

struct MessageReaction: Identifiable, Hashable, Codable, Sendable {
    let emoji: String
    let senderID: String?
    let isMine: Bool

    var id: String {
        "\(emoji)-\(senderID ?? "unknown")-\(isMine ? "me" : "other")"
    }
}

struct Message: Identifiable, Hashable, Codable, Sendable {
    let id: String
    let text: String
    let isFromMe: Bool
    let date: Date
    var media: Media?
    var reactions: [MessageReaction]

    init(
        id: String,
        text: String,
        isFromMe: Bool,
        date: Date,
        media: Media? = nil,
        reactions: [MessageReaction] = []
    ) {
        self.id = id
        self.text = text
        self.isFromMe = isFromMe
        self.date = date
        self.media = media
        self.reactions = reactions
    }

    var previewText: String {
        if !text.isEmpty {
            return text
        }
        if let media {
            switch media.kind {
            case .photo: return "Photo"
            case .gif: return "GIF"
            case .video: return "Video"
            }
        }
        return "No messages yet"
    }

    var reactionSummaries: [(emoji: String, count: Int, isMine: Bool)] {
        let grouped = Dictionary(grouping: reactions, by: \.emoji)
        return grouped
            .map { emoji, reactions in
                (
                    emoji: emoji,
                    count: reactions.count,
                    isMine: reactions.contains(where: \.isMine)
                )
            }
            .sorted { $0.emoji < $1.emoji }
    }
}

struct Conversation: Identifiable, Hashable, Codable, Sendable {
    let id: String
    let participant: Account
    var messages: [Message]
    var unreadCount: Int

    var lastMessage: Message? { messages.last }
    var lastDate: Date { messages.last?.date ?? .distantPast }

    var participantDisplayName: String {
        let name = participant.name.trimmingCharacters(in: .whitespacesAndNewlines)
        if !name.isEmpty { return name }
        let handle = participant.handle.trimmingCharacters(in: .whitespacesAndNewlines)
        return handle.isEmpty ? "Unknown account" : "@\(handle)"
    }
}

struct SunsetList: Identifiable, Hashable, Codable, Sendable {
    let id: String
    let name: String
    let description: String
    let memberCount: Int
    let icon: String
    let purpose: String
    let isOwner: Bool
    let isMember: Bool

    init(
        id: String = UUID().uuidString,
        name: String,
        description: String,
        memberCount: Int = 0,
        icon: String = "list.bullet",
        purpose: String = "",
        isOwner: Bool = false,
        isMember: Bool = false
    ) {
        self.id = id
        self.name = name
        self.description = description
        self.memberCount = memberCount
        self.icon = icon
        self.purpose = purpose
        self.isOwner = isOwner
        self.isMember = isMember
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(String.self, forKey: .id) ?? ""
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? ""
        description = try c.decodeIfPresent(String.self, forKey: .description) ?? ""
        memberCount = try c.decodeIfPresent(Int.self, forKey: .memberCount) ?? 0
        icon = try c.decodeIfPresent(String.self, forKey: .icon) ?? "list.bullet"
        purpose = try c.decodeIfPresent(String.self, forKey: .purpose) ?? ""
        isOwner = try c.decodeIfPresent(Bool.self, forKey: .isOwner) ?? false
        isMember = try c.decodeIfPresent(Bool.self, forKey: .isMember) ?? false
    }

    var isModerationList: Bool {
        purpose.lowercased().contains("modlist")
    }

    var purposeLabel: String {
        isModerationList ? "Moderation list" : "User list"
    }
}

struct AccountLabel: Identifiable, Hashable, Codable, Sendable {
    let id: String
    let value: String
    let source: String
    let uri: String
    let createdAt: String

    init(value: String, source: String, uri: String, createdAt: String) {
        self.value = value
        self.source = source
        self.uri = uri
        self.createdAt = createdAt
        self.id = "\(value)-\(source)-\(uri)-\(createdAt)"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            value: try c.decodeIfPresent(String.self, forKey: .value) ?? "",
            source: try c.decodeIfPresent(String.self, forKey: .source) ?? "",
            uri: try c.decodeIfPresent(String.self, forKey: .uri) ?? "",
            createdAt: try c.decodeIfPresent(String.self, forKey: .createdAt) ?? ""
        )
    }
}

struct AccountListSummary: Identifiable, Hashable, Codable, Sendable {
    let id: String
    let name: String
    let purpose: String
    let description: String
    let ownerHandle: String
    let isMember: Bool

    init(
        id: String,
        name: String,
        purpose: String,
        description: String,
        ownerHandle: String,
        isMember: Bool
    ) {
        self.id = id
        self.name = name
        self.purpose = purpose
        self.description = description
        self.ownerHandle = ownerHandle
        self.isMember = isMember
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(String.self, forKey: .id) ?? ""
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? ""
        purpose = try c.decodeIfPresent(String.self, forKey: .purpose) ?? ""
        description = try c.decodeIfPresent(String.self, forKey: .description) ?? ""
        ownerHandle = try c.decodeIfPresent(String.self, forKey: .ownerHandle) ?? ""
        isMember = try c.decodeIfPresent(Bool.self, forKey: .isMember) ?? false
    }

    var purposeLabel: String {
        let value = purpose.lowercased()
        if value.contains("modlist") { return "Moderation list" }
        if value.contains("curatelist") { return "User list" }
        return "List"
    }
}

struct AccountHistoryEntry: Identifiable, Hashable, Codable, Sendable {
    let id: String
    let value: String
    let at: String

    init(value: String, at: String) {
        self.value = value
        self.at = at
        self.id = "\(value)-\(at)"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let value = try c.decodeIfPresent(String.self, forKey: .value) ?? ""
        let at = try c.decodeIfPresent(String.self, forKey: .at) ?? ""
        self.init(value: value, at: at)
    }

    var date: Date? {
        guard !at.isEmpty else { return nil }
        return AppFormatters.iso8601Fractional.date(from: at)
            ?? AppFormatters.iso8601.date(from: at)
    }
}

/// Local snapshot of slow-changing profile header extras. Display cache only,
/// never an authorization or moderation signal.
struct ProfileHeaderExtras: Codable, Sendable {
    var details: AccountDetails?
    var detailsRefreshedAt: Date?
    var followersYouKnow: [Account]?
    var followersYouKnowRefreshedAt: Date?
}

struct AccountDetails: Identifiable, Hashable, Codable, Sendable {
    let id: String
    let did: String
    let handle: String
    let createdAt: String
    let joinedAt: String
    let lastActiveAt: String
    let handleHistory: [AccountHistoryEntry]
    let pdsHistory: [AccountHistoryEntry]
    let currentPDS: String
    let historyAvailable: Bool
    let historySource: String
    let historyError: String
    let isSelf: Bool
    let labels: [AccountLabel]
    let listsWithMembership: [AccountListSummary]
    let ownedLists: [AccountListSummary]
    let blockedAccounts: [Account]
    let accountBlocksViewer: Bool
    let viewerBlocksAccount: Bool
    let blockedByViewer: Bool
    let viewerBlocksAccountViaList: [AccountListSummary]
    let accountBlocksViewerViaList: [AccountListSummary]

    init(
        did: String,
        handle: String,
        createdAt: String,
        joinedAt: String = "",
        lastActiveAt: String = "",
        handleHistory: [AccountHistoryEntry] = [],
        pdsHistory: [AccountHistoryEntry] = [],
        currentPDS: String = "",
        historyAvailable: Bool = false,
        historySource: String = "",
        historyError: String = "",
        isSelf: Bool,
        labels: [AccountLabel],
        listsWithMembership: [AccountListSummary],
        ownedLists: [AccountListSummary],
        blockedAccounts: [Account],
        accountBlocksViewer: Bool,
        viewerBlocksAccount: Bool,
        blockedByViewer: Bool,
        viewerBlocksAccountViaList: [AccountListSummary],
        accountBlocksViewerViaList: [AccountListSummary]
    ) {
        self.did = did
        self.id = did
        self.handle = handle
        self.createdAt = createdAt
        self.joinedAt = joinedAt.isEmpty ? createdAt : joinedAt
        self.lastActiveAt = lastActiveAt
        self.handleHistory = handleHistory
        self.pdsHistory = pdsHistory
        self.currentPDS = currentPDS
        self.historyAvailable = historyAvailable
        self.historySource = historySource
        self.historyError = historyError
        self.isSelf = isSelf
        self.labels = labels
        self.listsWithMembership = listsWithMembership
        self.ownedLists = ownedLists
        self.blockedAccounts = blockedAccounts
        self.accountBlocksViewer = accountBlocksViewer
        self.viewerBlocksAccount = viewerBlocksAccount
        self.blockedByViewer = blockedByViewer
        self.viewerBlocksAccountViaList = viewerBlocksAccountViaList
        self.accountBlocksViewerViaList = accountBlocksViewerViaList
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        did = try c.decodeIfPresent(String.self, forKey: .did) ?? ""
        id = did
        handle = try c.decodeIfPresent(String.self, forKey: .handle) ?? ""
        createdAt = try c.decodeIfPresent(String.self, forKey: .createdAt) ?? ""
        let decodedJoinedAt = try c.decodeIfPresent(String.self, forKey: .joinedAt) ?? ""
        joinedAt = decodedJoinedAt.isEmpty ? createdAt : decodedJoinedAt
        lastActiveAt = try c.decodeIfPresent(String.self, forKey: .lastActiveAt) ?? ""
        handleHistory = try c.decodeIfPresent([AccountHistoryEntry].self, forKey: .handleHistory) ?? []
        pdsHistory = try c.decodeIfPresent([AccountHistoryEntry].self, forKey: .pdsHistory) ?? []
        currentPDS = try c.decodeIfPresent(String.self, forKey: .currentPDS) ?? ""
        historyAvailable = try c.decodeIfPresent(Bool.self, forKey: .historyAvailable) ?? false
        historySource = try c.decodeIfPresent(String.self, forKey: .historySource) ?? ""
        historyError = try c.decodeIfPresent(String.self, forKey: .historyError) ?? ""
        isSelf = try c.decodeIfPresent(Bool.self, forKey: .isSelf) ?? false
        labels = try c.decodeIfPresent([AccountLabel].self, forKey: .labels) ?? []
        listsWithMembership = try c.decodeIfPresent([AccountListSummary].self, forKey: .listsWithMembership) ?? []
        ownedLists = try c.decodeIfPresent([AccountListSummary].self, forKey: .ownedLists) ?? []
        blockedAccounts = try c.decodeIfPresent([Account].self, forKey: .blockedAccounts) ?? []
        accountBlocksViewer = try c.decodeIfPresent(Bool.self, forKey: .accountBlocksViewer) ?? false
        viewerBlocksAccount = try c.decodeIfPresent(Bool.self, forKey: .viewerBlocksAccount) ?? false
        blockedByViewer = try c.decodeIfPresent(Bool.self, forKey: .blockedByViewer) ?? false
        viewerBlocksAccountViaList = try c.decodeIfPresent([AccountListSummary].self, forKey: .viewerBlocksAccountViaList) ?? []
        accountBlocksViewerViaList = try c.decodeIfPresent([AccountListSummary].self, forKey: .accountBlocksViewerViaList) ?? []
    }
}

/// Shared formatter instances. `DateFormatter` creation is expensive, so keep
/// one per format instead of rebuilding in row bodies.
enum AppFormatters {
    static let joinedDate = dateFormatter("dd/MM/yyyy", locale: "en_US_POSIX")
    static let joinedDateTime = dateFormatter("dd/MM/yyyy, HH:mm", locale: "en_US_POSIX")
    static let compactDateTime = dateFormatter("dd/MM/yyyy HH:mm", locale: "en_US_POSIX")
    static let monthDay = dateFormatter("MMM d", locale: nil)
    static let fullDate = dateFormatter("h:mm a · MMM d, yyyy", locale: nil)
    static let mediumDateTime: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        return formatter
    }()

    static let iso8601 = ISO8601DateFormatter()
    static let iso8601Fractional: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()

    private static func dateFormatter(_ format: String, locale: String?) -> DateFormatter {
        let formatter = DateFormatter()
        if let locale {
            formatter.locale = Locale(identifier: locale)
        }
        formatter.dateFormat = format
        return formatter
    }
}

func formattedJoinedDate(_ value: String?, includeTime: Bool = false) -> String {
    guard let value, !value.isEmpty else { return "" }
    let date = AppFormatters.iso8601Fractional.date(from: value)
        ?? AppFormatters.iso8601.date(from: value)
    guard let date else { return value }
    let formatter = includeTime ? AppFormatters.joinedDateTime : AppFormatters.joinedDate
    return formatter.string(from: date)
}

func formatCount(_ count: Int) -> String {
    if count >= 1_000_000 {
        return trimmedNumber(Double(count) / 1_000_000.0) + "M"
    }
    if count >= 1_000 {
        return trimmedNumber(Double(count) / 1_000.0) + "K"
    }
    return "\(count)"
}

private func trimmedNumber(_ value: Double) -> String {
    let formatted = String(format: "%.1f", value)
    return formatted.hasSuffix(".0") ? String(formatted.dropLast(2)) : formatted
}

func shortRelativeTime(from date: Date) -> String {
    let seconds = max(0, Date().timeIntervalSince(date))
    if seconds < 60 { return "now" }
    if seconds < 3_600 { return "\(Int(seconds / 60))m" }
    if seconds < 86_400 { return "\(Int(seconds / 3_600))h" }
    if seconds < 604_800 { return "\(Int(seconds / 86_400))d" }
    return AppFormatters.monthDay.string(from: date)
}

func fullRelativeDate(from date: Date) -> String {
    AppFormatters.fullDate.string(from: date)
}

func stableHex(for string: String) -> UInt32 {
    var hash: UInt32 = 2_166_136_261
    for byte in string.utf8 {
        hash = (hash ^ UInt32(byte)) &* 16_777_619
    }
    let palette: [UInt32] = [
        0x0085FF, 0x7856FF, 0x10B981, 0xFF7A00,
        0xF91880, 0x00C2FF, 0x8B5CF6, 0x10B981
    ]
    return palette[Int(hash % UInt32(palette.count))]
}

extension String {
    /// Stable form for saved-account keys, notes, drafts, and compose windows.
    /// Trim whitespace, drop a leading `@`, and lowercase, since handles ignore case.
    var normalizedBlueskyHandle: String {
        trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "@"))
            .lowercased()
    }
}

extension Color {
    init(hex: UInt32, alpha: Double = 1) {
        let red = Double((hex >> 16) & 0xFF) / 255.0
        let green = Double((hex >> 8) & 0xFF) / 255.0
        let blue = Double(hex & 0xFF) / 255.0
        self.init(.sRGB, red: red, green: green, blue: blue, opacity: alpha)
    }
}

extension NSColor {
    convenience init(hex: UInt32, alpha: CGFloat = 1) {
        let red = CGFloat((hex >> 16) & 0xFF) / 255.0
        let green = CGFloat((hex >> 8) & 0xFF) / 255.0
        let blue = CGFloat(hex & 0xFF) / 255.0
        self.init(srgbRed: red, green: green, blue: blue, alpha: alpha)
    }
}
