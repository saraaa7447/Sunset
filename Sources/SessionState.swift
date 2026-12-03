import AppKit
import Foundation

struct ComposeSessionState: Codable {
    var id: UUID
    var accountHandle: String
    var windowFrame: CGRect
    var text: String
    var attachments: [DraftAttachment]
    var poll: SkeetPoll?
    var replyToSkeet: Skeet?
    var replyToID: String?
    var replyToHandle: String?
    var replyDisplay: QuotedSkeet?
    var quoteSkeet: Skeet?
    var quoteURL: String?
    var quoteDisplay: QuotedSkeet?
    var editingSkeet: Skeet?
    var draftID: UUID?
    var draftCreatedAt: Date?
}

struct ImageViewerSessionState: Codable {
    var accountHandle: String
    var windowFrame: CGRect
    var skeet: Skeet
    var mediaIndex: Int
}

struct NavigationSessionState: Codable {
    var accountHandle: String
    var selectedPanel: Panel
    var homeFeed: HomeFeed
    var selectedProfileTab: ProfileTab
    var notificationFilter: NotificationFilter
    var exploreQuery: String
    var selectedSkeet: Skeet?
    var selectedProfile: Account?
    var selectedListName: String?
    var selectedProfileConnections: ProfileConnectionsSelection?
    var selectedAboutAccount: Account?

    init(
        accountHandle: String,
        selectedPanel: Panel,
        homeFeed: HomeFeed,
        selectedProfileTab: ProfileTab,
        notificationFilter: NotificationFilter,
        exploreQuery: String,
        selectedSkeet: Skeet?,
        selectedProfile: Account?,
        selectedListName: String?,
        selectedProfileConnections: ProfileConnectionsSelection? = nil,
        selectedAboutAccount: Account? = nil
    ) {
        self.accountHandle = accountHandle
        self.selectedPanel = selectedPanel
        self.homeFeed = homeFeed
        self.selectedProfileTab = selectedProfileTab
        self.notificationFilter = notificationFilter
        self.exploreQuery = exploreQuery
        self.selectedSkeet = selectedSkeet
        self.selectedProfile = selectedProfile
        self.selectedListName = selectedListName
        self.selectedProfileConnections = selectedProfileConnections
        self.selectedAboutAccount = selectedAboutAccount
    }

    /// Missing connection keys decode as nil.
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        accountHandle = try container.decode(String.self, forKey: .accountHandle)
        selectedPanel = try container.decode(Panel.self, forKey: .selectedPanel)
        homeFeed = try container.decode(HomeFeed.self, forKey: .homeFeed)
        selectedProfileTab = try container.decode(ProfileTab.self, forKey: .selectedProfileTab)
        notificationFilter = try container.decode(NotificationFilter.self, forKey: .notificationFilter)
        exploreQuery = try container.decode(String.self, forKey: .exploreQuery)
        selectedSkeet = try container.decodeIfPresent(Skeet.self, forKey: .selectedSkeet)
        selectedProfile = try container.decodeIfPresent(Account.self, forKey: .selectedProfile)
        selectedListName = try container.decodeIfPresent(String.self, forKey: .selectedListName)
        selectedProfileConnections = try container.decodeIfPresent(
            ProfileConnectionsSelection.self,
            forKey: .selectedProfileConnections
        )
        selectedAboutAccount = try container.decodeIfPresent(Account.self, forKey: .selectedAboutAccount)
    }
}

struct AppSessionState: Codable {
    var savedAt: Date
    var composeSessions: [ComposeSessionState]
    var imageViewers: [ImageViewerSessionState]
    var primaryNavigation: NavigationSessionState?

    static let empty = AppSessionState(
        savedAt: Date(),
        composeSessions: [],
        imageViewers: [],
        primaryNavigation: nil
    )

    init(
        savedAt: Date,
        composeSessions: [ComposeSessionState],
        imageViewers: [ImageViewerSessionState],
        primaryNavigation: NavigationSessionState?
    ) {
        self.savedAt = savedAt
        self.composeSessions = composeSessions
        self.imageViewers = imageViewers
        self.primaryNavigation = primaryNavigation
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        savedAt = try container.decodeIfPresent(Date.self, forKey: .savedAt) ?? Date()
        composeSessions = try container.decodeIfPresent(
            [ComposeSessionState].self,
            forKey: .composeSessions
        ) ?? []
        if let imageViewers = try container.decodeIfPresent(
            [ImageViewerSessionState].self,
            forKey: .imageViewers
        ) {
            self.imageViewers = imageViewers
        } else if let imageViewer = try container.decodeIfPresent(
            ImageViewerSessionState.self,
            forKey: .imageViewer
        ) {
            // Fall back to a single stored viewer.
            self.imageViewers = [imageViewer]
        } else {
            self.imageViewers = []
        }
        primaryNavigation = try container.decodeIfPresent(
            NavigationSessionState.self,
            forKey: .primaryNavigation
        )
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(savedAt, forKey: .savedAt)
        try container.encode(composeSessions, forKey: .composeSessions)
        try container.encode(imageViewers, forKey: .imageViewers)
        try container.encodeIfPresent(primaryNavigation, forKey: .primaryNavigation)
    }

    private enum CodingKeys: String, CodingKey {
        case savedAt
        case composeSessions
        case imageViewers
        case imageViewer
        case primaryNavigation
    }
}

@MainActor
final class SessionStateStore {
    static let shared = SessionStateStore()

    private let fileURL: URL
    private var persistTask: Task<Void, Never>?

    private init() {
        let support = FileManager.default.urls(
            for: .applicationSupportDirectory,
            in: .userDomainMask
        ).first ?? FileManager.default.homeDirectoryForCurrentUser
        fileURL = support
            .appendingPathComponent("Sunset", isDirectory: true)
            .appendingPathComponent("session_state.json")
    }

    func load() -> AppSessionState {
        guard let data = try? Data(contentsOf: fileURL) else { return .empty }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return (try? decoder.decode(AppSessionState.self, from: data)) ?? .empty
    }

    func save(_ state: AppSessionState) {
        persistTask?.cancel()
        let url = fileURL
        persistTask = Task.detached(priority: .utility) {
            Self.write(state, to: url)
        }
    }

    func flush(_ state: AppSessionState) {
        persistTask?.cancel()
        persistTask = nil
        Self.write(state, to: fileURL)
    }

    func clear() {
        persistTask?.cancel()
        persistTask = nil
        try? FileManager.default.removeItem(at: fileURL)
    }

    private nonisolated static func write(_ state: AppSessionState, to url: URL) {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        guard let data = try? encoder.encode(state) else { return }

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
}
